#define _WIN32_WINNT 0x0601
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d11.h>

#define MAX_PATCHED_VTBLS 16
#define MAX_REMAPPED_TEX 1024

typedef struct PatchedVtbl {
    ID3D11DeviceVtbl *vtbl;
    ID3D11DeviceVtbl orig;
} PatchedVtbl;

static INIT_ONCE g_init_once = INIT_ONCE_STATIC_INIT;
static SRWLOCK g_vtbl_lock = SRWLOCK_INIT;
static SRWLOCK g_remap_lock = SRWLOCK_INIT;

static HMODULE g_real_d3d11 = NULL;
static PFN_D3D11_CREATE_DEVICE g_real_create_device = NULL;
static PFN_D3D11_CREATE_DEVICE_AND_SWAP_CHAIN g_real_create_device_and_swap = NULL;

static PatchedVtbl g_patched[MAX_PATCHED_VTBLS];
static int g_patched_count = 0;

static ID3D11Resource *g_remapped_tex[MAX_REMAPPED_TEX];
static int g_remapped_count = 0;
static int g_remapped_next = 0;

static BOOL CALLBACK init_once_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;

    g_real_d3d11 = LoadLibraryA("C:\\Windows\\System32\\d3d11.dll");
    if (g_real_d3d11) {
        g_real_create_device = (PFN_D3D11_CREATE_DEVICE)(void *)GetProcAddress(
            g_real_d3d11, "D3D11CreateDevice");
        g_real_create_device_and_swap = (PFN_D3D11_CREATE_DEVICE_AND_SWAP_CHAIN)(void *)GetProcAddress(
            g_real_d3d11, "D3D11CreateDeviceAndSwapChain");
    }
    return TRUE;
}

static void ensure_init(void) {
    InitOnceExecuteOnce(&g_init_once, init_once_cb, NULL, NULL);
}

static void record_remapped_tex(ID3D11Texture2D *tex) {
    if (!tex) {
        return;
    }
    ID3D11Resource *res = (ID3D11Resource *)tex;
    AcquireSRWLockExclusive(&g_remap_lock);
    for (int i = 0; i < g_remapped_count; i++) {
        if (g_remapped_tex[i] == res) {
            ReleaseSRWLockExclusive(&g_remap_lock);
            return;
        }
    }
    g_remapped_tex[g_remapped_next] = res;
    g_remapped_next = (g_remapped_next + 1) % MAX_REMAPPED_TEX;
    if (g_remapped_count < MAX_REMAPPED_TEX) {
        __atomic_store_n(&g_remapped_count, g_remapped_count + 1, __ATOMIC_RELEASE);
    }
    ReleaseSRWLockExclusive(&g_remap_lock);
}

static int is_remapped_tex(ID3D11Resource *res) {
    if (!res || __atomic_load_n(&g_remapped_count, __ATOMIC_ACQUIRE) == 0) {
        return 0;
    }
    int found = 0;
    AcquireSRWLockShared(&g_remap_lock);
    for (int i = 0; i < g_remapped_count; i++) {
        if (g_remapped_tex[i] == res) {
            found = 1;
            break;
        }
    }
    ReleaseSRWLockShared(&g_remap_lock);
    return found;
}

static const ID3D11DeviceVtbl *find_orig_vtbl(ID3D11Device *dev) {
    if (!dev) {
        return NULL;
    }
    ID3D11DeviceVtbl *vtbl = dev->lpVtbl;
    const ID3D11DeviceVtbl *res = NULL;

    AcquireSRWLockShared(&g_vtbl_lock);
    for (int i = 0; i < g_patched_count; i++) {
        if (g_patched[i].vtbl == vtbl) {
            res = &g_patched[i].orig;
            break;
        }
    }
    ReleaseSRWLockShared(&g_vtbl_lock);
    return res;
}

static HRESULT WINAPI hook_CreateTexture2D(
    ID3D11Device *This,
    const D3D11_TEXTURE2D_DESC *pDesc,
    const D3D11_SUBRESOURCE_DATA *pInitialData,
    ID3D11Texture2D **ppTexture2D)
{
    const ID3D11DeviceVtbl *orig = find_orig_vtbl(This);
    if (!orig || !orig->CreateTexture2D) {
        return E_FAIL;
    }
    HRESULT hr = orig->CreateTexture2D(This, pDesc, pInitialData, ppTexture2D);
    if (hr == E_INVALIDARG &&
        pDesc &&
        pDesc->Format == DXGI_FORMAT_B8G8R8A8_UNORM &&
        (pDesc->BindFlags & D3D11_BIND_UNORDERED_ACCESS))
    {
        /* Fallback to RGBA8_UNORM when the virtual GPU rejects BGRA8 UAV textures. */
        D3D11_TEXTURE2D_DESC desc2 = *pDesc;
        desc2.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        hr = orig->CreateTexture2D(This, &desc2, pInitialData, ppTexture2D);
        if (SUCCEEDED(hr) && ppTexture2D && *ppTexture2D) {
            record_remapped_tex(*ppTexture2D);
        }
    }
    return hr;
}

static HRESULT WINAPI hook_CreateShaderResourceView(
    ID3D11Device *This,
    ID3D11Resource *pResource,
    const D3D11_SHADER_RESOURCE_VIEW_DESC *pDesc,
    ID3D11ShaderResourceView **ppSRView)
{
    const ID3D11DeviceVtbl *orig = find_orig_vtbl(This);
    if (!orig || !orig->CreateShaderResourceView) {
        return E_FAIL;
    }
    if (pDesc && pDesc->Format == DXGI_FORMAT_B8G8R8A8_UNORM && is_remapped_tex(pResource)) {
        D3D11_SHADER_RESOURCE_VIEW_DESC desc2 = *pDesc;
        desc2.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        return orig->CreateShaderResourceView(This, pResource, &desc2, ppSRView);
    }
    return orig->CreateShaderResourceView(This, pResource, pDesc, ppSRView);
}

static HRESULT WINAPI hook_CreateUnorderedAccessView(
    ID3D11Device *This,
    ID3D11Resource *pResource,
    const D3D11_UNORDERED_ACCESS_VIEW_DESC *pDesc,
    ID3D11UnorderedAccessView **ppUAView)
{
    const ID3D11DeviceVtbl *orig = find_orig_vtbl(This);
    if (!orig || !orig->CreateUnorderedAccessView) {
        return E_FAIL;
    }
    if (pDesc && pDesc->Format == DXGI_FORMAT_B8G8R8A8_UNORM && is_remapped_tex(pResource)) {
        D3D11_UNORDERED_ACCESS_VIEW_DESC desc2 = *pDesc;
        desc2.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        return orig->CreateUnorderedAccessView(This, pResource, &desc2, ppUAView);
    }
    return orig->CreateUnorderedAccessView(This, pResource, pDesc, ppUAView);
}

static HRESULT WINAPI hook_CreateRenderTargetView(
    ID3D11Device *This,
    ID3D11Resource *pResource,
    const D3D11_RENDER_TARGET_VIEW_DESC *pDesc,
    ID3D11RenderTargetView **ppRTView)
{
    const ID3D11DeviceVtbl *orig = find_orig_vtbl(This);
    if (!orig || !orig->CreateRenderTargetView) {
        return E_FAIL;
    }
    if (pDesc && pDesc->Format == DXGI_FORMAT_B8G8R8A8_UNORM && is_remapped_tex(pResource)) {
        D3D11_RENDER_TARGET_VIEW_DESC desc2 = *pDesc;
        desc2.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        return orig->CreateRenderTargetView(This, pResource, &desc2, ppRTView);
    }
    return orig->CreateRenderTargetView(This, pResource, pDesc, ppRTView);
}

static void maybe_patch_device_vtbl(ID3D11Device *dev) {
    if (!dev || !dev->lpVtbl) {
        return;
    }
    ID3D11DeviceVtbl *vtbl = dev->lpVtbl;
    AcquireSRWLockExclusive(&g_vtbl_lock);
    for (int i = 0; i < g_patched_count; i++) {
        if (g_patched[i].vtbl == vtbl) {
            ReleaseSRWLockExclusive(&g_vtbl_lock);
            return;
        }
    }
    if (g_patched_count < MAX_PATCHED_VTBLS) {
        DWORD old_prot = 0;
        if (VirtualProtect(vtbl, sizeof(ID3D11DeviceVtbl), PAGE_EXECUTE_READWRITE, &old_prot)) {
            PatchedVtbl *slot = &g_patched[g_patched_count++];
            slot->vtbl = vtbl;
            slot->orig = *vtbl;

            vtbl->CreateTexture2D = hook_CreateTexture2D;
            vtbl->CreateShaderResourceView = hook_CreateShaderResourceView;
            vtbl->CreateUnorderedAccessView = hook_CreateUnorderedAccessView;
            vtbl->CreateRenderTargetView = hook_CreateRenderTargetView;

            DWORD dummy = 0;
            VirtualProtect(vtbl, sizeof(ID3D11DeviceVtbl), old_prot, &dummy);
        }
    }
    ReleaseSRWLockExclusive(&g_vtbl_lock);
}

HRESULT WINAPI D3D11CreateDevice(
    IDXGIAdapter *pAdapter,
    D3D_DRIVER_TYPE DriverType,
    HMODULE Software,
    UINT Flags,
    const D3D_FEATURE_LEVEL *pFeatureLevels,
    UINT FeatureLevels,
    UINT SDKVersion,
    ID3D11Device **ppDevice,
    D3D_FEATURE_LEVEL *pFeatureLevel,
    ID3D11DeviceContext **ppImmediateContext)
{
    ensure_init();
    if (!g_real_create_device) {
        return E_FAIL;
    }
    HRESULT hr = g_real_create_device(
        pAdapter, DriverType, Software, Flags, pFeatureLevels,
        FeatureLevels, SDKVersion, ppDevice, pFeatureLevel, ppImmediateContext);
    if (SUCCEEDED(hr) && ppDevice && *ppDevice) {
        maybe_patch_device_vtbl(*ppDevice);
    }
    return hr;
}

HRESULT WINAPI D3D11CreateDeviceAndSwapChain(
    IDXGIAdapter *pAdapter,
    D3D_DRIVER_TYPE DriverType,
    HMODULE Software,
    UINT Flags,
    const D3D_FEATURE_LEVEL *pFeatureLevels,
    UINT FeatureLevels,
    UINT SDKVersion,
    const DXGI_SWAP_CHAIN_DESC *pSwapChainDesc,
    IDXGISwapChain **ppSwapChain,
    ID3D11Device **ppDevice,
    D3D_FEATURE_LEVEL *pFeatureLevel,
    ID3D11DeviceContext **ppImmediateContext)
{
    ensure_init();
    if (!g_real_create_device_and_swap) {
        return E_FAIL;
    }
    HRESULT hr = g_real_create_device_and_swap(
        pAdapter, DriverType, Software, Flags, pFeatureLevels,
        FeatureLevels, SDKVersion, pSwapChainDesc, ppSwapChain,
        ppDevice, pFeatureLevel, ppImmediateContext);
    if (SUCCEEDED(hr) && ppDevice && *ppDevice) {
        maybe_patch_device_vtbl(*ppDevice);
    }
    return hr;
}

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(hinst);
    }
    return TRUE;
}
