/*
 * d3d11bench.c - Direct3D 11 micro benchmark for the E0 research.
 *
 * Cross-compiled as an x64 PE with mingw-w64 and meant to run inside a
 * Windows ARM64 guest (x64 emulation), to compare WARP with a paravirtual
 * 3D GPU driver. See README.md for options and the result format.
 */
#define __USE_MINGW_ANSI_STDIO 1
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX

#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <dxgi1_2.h>
#include <dxgi1_4.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#if defined(__x86_64__) || defined(_M_X64)
#define PROCESS_ARCH "x86_64"
#else
#define PROCESS_ARCH "other"
#endif

enum {
    EXIT_OK = 0,
    EXIT_USAGE = 1,
    EXIT_DEVICE = 2,
    EXIT_SHADER = 3,
    EXIT_SWAPCHAIN = 4,
    EXIT_RUNTIME = 5,
    EXIT_ABORTED = 6
};

enum {
    SCENE_PRESENT = 0,
    SCENE_TRIS,
    SCENE_FILL,
    SCENE_COUNT
};

#define DEFAULT_SECONDS 10.0
#define WARMUP_SECONDS 2.0
#define SYNC_TIMEOUT_SECONDS 30.0
#define TITLE_INTERVAL_SECONDS 0.5
#define BUFFER_COUNT 2
#define TRIS_INSTANCES 20000u
#define FILL_QUADS_DEFAULT 16
#define FILL_QUADS_MAX 1024
#define TIMELINE_SLACK_BUCKETS 3
#define MAX_PATH_CHARS 1024

static const char *const kSceneKey[SCENE_COUNT] = {"present", "tris", "fill"};
static const wchar_t *const kSceneKeyW[SCENE_COUNT] = {L"present", L"tris", L"fill"};
static const wchar_t *const kSceneTitle[SCENE_COUNT] = {
    L"present",
    L"tris (20000 instances)",
    L"fill (ALU loop)"
};

/* Triangles on a 200 x 100 grid, one DrawInstanced call. */
static const char kTrisHlsl[] =
    "cbuffer Params : register(b0)\n"
    "{\n"
    "    float4 params;\n"
    "};\n"
    "struct VSOut\n"
    "{\n"
    "    float4 pos : SV_POSITION;\n"
    "    float4 col : COLOR0;\n"
    "};\n"
    "VSOut VSMain(uint vid : SV_VertexID, uint iid : SV_InstanceID)\n"
    "{\n"
    "    uint gx = iid % 200u;\n"
    "    uint gy = iid / 200u;\n"
    "    float2 centre = float2(((float)gx + 0.5f) / 200.0f * 2.0f - 1.0f,\n"
    "                           ((float)gy + 0.5f) / 100.0f * 2.0f - 1.0f);\n"
    "    float2 v;\n"
    "    if (vid == 0u) v = float2(0.0f, 1.0f);\n"
    "    else if (vid == 1u) v = float2(-0.87f, -0.5f);\n"
    "    else v = float2(0.87f, -0.5f);\n"
    "    float a = params.x + (float)iid * 0.0031f;\n"
    "    float c = cos(a);\n"
    "    float s = sin(a);\n"
    "    v = float2(v.x * c - v.y * s, v.x * s + v.y * c) * 0.012f;\n"
    "    v.x /= params.y;\n"
    "    VSOut o;\n"
    "    o.pos = float4(centre + v, 0.5f, 1.0f);\n"
    "    o.col = float4(0.5f + 0.5f * sin((float)gx * 0.157f + params.z),\n"
    "                   0.5f + 0.5f * cos((float)gy * 0.21f + params.z * 0.7f),\n"
    "                   0.5f + 0.5f * sin((float)(gx + gy) * 0.05f),\n"
    "                   1.0f);\n"
    "    return o;\n"
    "}\n"
    "float4 PSMain(VSOut i) : SV_TARGET\n"
    "{\n"
    "    return i.col;\n"
    "}\n";

/* Alpha-blended full-screen quads (count in params.w) with a 64-step ALU loop per pixel. */
static const char kFillHlsl[] =
    "cbuffer Params : register(b0)\n"
    "{\n"
    "    float4 params;\n"
    "};\n"
    "struct VSOut\n"
    "{\n"
    "    float4 pos : SV_POSITION;\n"
    "    float layer : TEXCOORD0;\n"
    "};\n"
    "VSOut VSFill(uint vid : SV_VertexID, uint iid : SV_InstanceID)\n"
    "{\n"
    "    float x = ((vid == 2u) || (vid == 4u) || (vid == 5u)) ? 1.0f : -1.0f;\n"
    "    float y = ((vid == 1u) || (vid == 2u) || (vid == 4u)) ? 1.0f : -1.0f;\n"
    "    VSOut o;\n"
    "    o.pos = float4(x, y, 0.0f, 1.0f);\n"
    "    o.layer = (float)iid / max(params.w, 1.0f);\n"
    "    return o;\n"
    "}\n"
    "float4 PSFill(VSOut i) : SV_TARGET\n"
    "{\n"
    "    float2 q = i.pos.xy * 0.004f;\n"
    "    float acc = 0.0f;\n"
    "    [loop]\n"
    "    for (int k = 0; k < 64; ++k)\n"
    "    {\n"
    "        float fk = (float)k + 1.0f;\n"
    "        acc += sin(q.x * fk + params.z + i.layer * 3.0f) * cos(q.y * fk - params.z);\n"
    "    }\n"
    "    float v = 0.5f + 0.5f * sin(acc * 0.1f);\n"
    "    return float4(v, 0.5f + 0.5f * i.layer, 1.0f - v, 0.35f);\n"
    "}\n";

typedef struct Bench {
    int warp;
    int width;
    int height;
    double seconds;
    int timeline;
    int fillQuads;
    int sceneOn[SCENE_COUNT];
    const char *failedCall;
    wchar_t outPath[MAX_PATH_CHARS];
    FILE *out;

    LARGE_INTEGER freq;
    double benchStart;

    HWND hwnd;
    ID3D11Device *dev;
    ID3D11DeviceContext *ctx;
    D3D_FEATURE_LEVEL featureLevel;
    IDXGIFactory2 *factory;
    IDXGISwapChain *swap;
    IDXGISwapChain3 *swap3;
    const char *swapEffect;
    HRESULT flipHr;
    ID3D11RenderTargetView *rtv[BUFFER_COUNT];

    ID3D11VertexShader *vsTris;
    ID3D11PixelShader *psSolid;
    ID3D11VertexShader *vsFill;
    ID3D11PixelShader *psFill;
    ID3D11Buffer *cb;
    ID3D11BlendState *blend;
    ID3D11Query *query;
} Bench;

typedef struct Samples {
    double *ms;
    size_t count;
    size_t capacity;
} Samples;

#define SAFE_RELEASE(p, fn) \
    do {                    \
        if (p) {            \
            fn(p);          \
            (p) = NULL;     \
        }                   \
    } while (0)

/* ---------- output ---------- */

static void emit_raw(Bench *b, const char *s)
{
    fputs(s, stdout);
    if (b->out) {
        fputs(s, b->out);
    }
}

static void emit(Bench *b, const char *fmt, ...)
{
    char line[2048];
    va_list ap;

    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    emit_raw(b, line);
}

static void flush_all(Bench *b)
{
    fflush(stdout);
    if (b->out) {
        fflush(b->out);
    }
}

/* Local time as ISO 8601 with seconds, e.g. 2026-11-30T09:15:02. */
static void emit_local_time(Bench *b, const char *key)
{
    SYSTEMTIME st;

    GetLocalTime(&st);
    emit(b, "%s=%04d-%02d-%02dT%02d:%02d:%02d\n", key,
         st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
}

static int finish_fail(Bench *b, const char *status, HRESULT hr, int code)
{
    emit_local_time(b, "end_time");
    emit(b, "status=%s\nhresult=0x%08lx\n", status, (unsigned long)hr);
    flush_all(b);
    return code;
}

/* ---------- arguments and output file ---------- */

static int usage(void)
{
    fputs("usage: d3d11bench.exe [--warp] [--out PATH] [--seconds N] "
          "[--width W] [--height H] [--timeline] [--scenes LIST] "
          "[--fill-quads N]\n"
          "  LIST: comma separated subset of present,tris,fill (order is fixed)\n",
          stderr);
    return 0;
}

/* Parses a comma separated scene list into b->sceneOn. Returns 0 on any unknown or empty name. */
static int parse_scenes(Bench *b, const wchar_t *list)
{
    const wchar_t *p = list;
    int on[SCENE_COUNT];

    memset(on, 0, sizeof on);
    for (;;) {
        const wchar_t *comma = wcschr(p, L',');
        size_t len = comma ? (size_t)(comma - p) : wcslen(p);
        int found = -1;
        int i;

        for (i = 0; i < SCENE_COUNT; ++i) {
            if (len == wcslen(kSceneKeyW[i]) && wcsncmp(p, kSceneKeyW[i], len) == 0) {
                found = i;
            }
        }
        if (found < 0) {
            return 0;
        }
        on[found] = 1;
        if (!comma) {
            break;
        }
        p = comma + 1;
    }
    memcpy(b->sceneOn, on, sizeof on);
    return 1;
}

static int parse_args(Bench *b, int argc, wchar_t **argv, const wchar_t **outArg)
{
    int i;

    for (i = 1; i < argc; ++i) {
        const wchar_t *a = argv[i];

        if (wcscmp(a, L"--warp") == 0) {
            b->warp = 1;
        } else if (wcscmp(a, L"--timeline") == 0) {
            b->timeline = 1;
        } else if (wcscmp(a, L"--scenes") == 0 && i + 1 < argc) {
            if (!parse_scenes(b, argv[++i])) {
                return usage();
            }
        } else if (wcscmp(a, L"--fill-quads") == 0 && i + 1 < argc) {
            wchar_t *end = NULL;
            long v = wcstol(argv[++i], &end, 10);

            if (end == argv[i] || *end != L'\0' || v < 1 || v > FILL_QUADS_MAX) {
                return usage();
            }
            b->fillQuads = (int)v;
        } else if (wcscmp(a, L"--out") == 0 && i + 1 < argc) {
            *outArg = argv[++i];
        } else if (wcscmp(a, L"--seconds") == 0 && i + 1 < argc) {
            wchar_t *end = NULL;
            double v = wcstod(argv[++i], &end);

            if (end == argv[i] || !(v > 0.0) || v > 3600.0) {
                return usage();
            }
            b->seconds = v;
        } else if (wcscmp(a, L"--width") == 0 && i + 1 < argc) {
            wchar_t *end = NULL;
            long v = wcstol(argv[++i], &end, 10);

            if (end == argv[i] || v < 64 || v > 8192) {
                return usage();
            }
            b->width = (int)v;
        } else if (wcscmp(a, L"--height") == 0 && i + 1 < argc) {
            wchar_t *end = NULL;
            long v = wcstol(argv[++i], &end, 10);

            if (end == argv[i] || v < 64 || v > 8192) {
                return usage();
            }
            b->height = (int)v;
        } else {
            return usage();
        }
    }
    return 1;
}

static int open_output(Bench *b, const wchar_t *explicitPath)
{
    if (explicitPath) {
        swprintf(b->outPath, MAX_PATH_CHARS, L"%ls", explicitPath);
    } else {
        wchar_t pub[MAX_PATH_CHARS];
        wchar_t dir[MAX_PATH_CHARS];
        SYSTEMTIME st;
        DWORD len = GetEnvironmentVariableW(L"PUBLIC", pub, MAX_PATH_CHARS);

        if (len == 0 || len >= MAX_PATH_CHARS) {
            wcscpy(pub, L"C:\\Users\\Public");
        }
        swprintf(dir, MAX_PATH_CHARS, L"%ls\\e0", pub);
        if (!CreateDirectoryW(dir, NULL) && GetLastError() != ERROR_ALREADY_EXISTS) {
            fprintf(stderr, "cannot create %ls (error %lu)\n", dir, GetLastError());
            return 0;
        }
        GetLocalTime(&st);
        swprintf(b->outPath, MAX_PATH_CHARS,
                 L"%ls\\result-%04d%02d%02d-%02d%02d%02d%ls.txt", dir,
                 st.wYear, st.wMonth, st.wDay,
                 st.wHour, st.wMinute, st.wSecond,
                 b->warp ? L"-warp" : L"");
    }

    b->out = _wfopen(b->outPath, L"wb");
    if (!b->out) {
        fprintf(stderr, "cannot open %ls\n", b->outPath);
        return 0;
    }
    return 1;
}

/* ---------- timing ---------- */

static double now_s(const Bench *b)
{
    LARGE_INTEGER t;

    QueryPerformanceCounter(&t);
    return (double)t.QuadPart / (double)b->freq.QuadPart;
}

static double process_cpu_seconds(void)
{
    FILETIME creation, exitTime, kernel, user;
    ULARGE_INTEGER k, u;

    memset(&creation, 0, sizeof creation);
    memset(&exitTime, 0, sizeof exitTime);
    GetProcessTimes(GetCurrentProcess(), &creation, &exitTime, &kernel, &user);
    k.LowPart = kernel.dwLowDateTime;
    k.HighPart = kernel.dwHighDateTime;
    u.LowPart = user.dwLowDateTime;
    u.HighPart = user.dwHighDateTime;
    return (double)(k.QuadPart + u.QuadPart) * 1e-7;
}

static int push_sample(Samples *s, double ms)
{
    if (s->count == s->capacity) {
        size_t cap = s->capacity ? s->capacity * 2 : 4096;
        double *p = realloc(s->ms, cap * sizeof *p);

        if (!p) {
            return 0;
        }
        s->ms = p;
        s->capacity = cap;
    }
    s->ms[s->count++] = ms;
    return 1;
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a;
    double y = *(const double *)b;

    return (x < y) ? -1 : ((x > y) ? 1 : 0);
}

/* ---------- Win32 window and message pump ---------- */

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_DESTROY) {
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* Returns 0 when the window asked to quit. */
static int pump(void)
{
    MSG msg;

    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
        if (msg.message == WM_QUIT) {
            return 0;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 1;
}

static int create_window(Bench *b)
{
    WNDCLASSEXW wc;
    HINSTANCE inst = GetModuleHandleW(NULL);
    RECT rc = {0, 0, 0, 0};

    memset(&wc, 0, sizeof wc);
    wc.cbSize = sizeof wc;
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.lpszClassName = L"D3D11BenchWindow";
    if (!RegisterClassExW(&wc)) {
        return 0;
    }

    rc.right = b->width;
    rc.bottom = b->height;
    AdjustWindowRect(&rc, WS_OVERLAPPEDWINDOW, FALSE);
    b->hwnd = CreateWindowExW(0, L"D3D11BenchWindow", L"D3D11 bench",
                              WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
                              rc.right - rc.left, rc.bottom - rc.top,
                              NULL, NULL, inst, NULL);
    if (!b->hwnd) {
        return 0;
    }
    ShowWindow(b->hwnd, SW_SHOWDEFAULT);
    pump();
    return 1;
}

static void set_title(Bench *b, int scene, double fps)
{
    wchar_t title[256];

    swprintf(title, sizeof title / sizeof title[0],
             L"D3D11 bench | %ls | %.1f fps", kSceneTitle[scene], fps);
    SetWindowTextW(b->hwnd, title);
}

/* ---------- system information ---------- */

static void report_os_version(Bench *b)
{
    typedef LONG(WINAPI * RtlGetVersionFn)(OSVERSIONINFOW *);
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    RtlGetVersionFn fn = NULL;
    OSVERSIONINFOW ver;

    if (ntdll) {
        fn = (RtlGetVersionFn)(void *)GetProcAddress(ntdll, "RtlGetVersion");
    }
    memset(&ver, 0, sizeof ver);
    ver.dwOSVersionInfoSize = sizeof ver;
    if (fn && fn(&ver) == 0) {
        emit(b, "os_version=%lu.%lu.%lu\n",
             ver.dwMajorVersion, ver.dwMinorVersion, ver.dwBuildNumber);
    } else {
        emit(b, "os_version=unavailable\n");
    }
}

static void report_native_machine(Bench *b)
{
    typedef BOOL(WINAPI * IsWow64Process2Fn)(HANDLE, USHORT *, USHORT *);
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    IsWow64Process2Fn fn = NULL;
    USHORT processMachine = 0;
    USHORT nativeMachine = 0;

    if (k32) {
        fn = (IsWow64Process2Fn)(void *)GetProcAddress(k32, "IsWow64Process2");
    }
    if (fn && fn(GetCurrentProcess(), &processMachine, &nativeMachine)) {
        emit(b, "wow64_process_machine=0x%04x\nnative_machine=0x%04x\n",
             (unsigned)processMachine, (unsigned)nativeMachine);
    } else {
        emit(b, "native_machine=unavailable\n");
    }
}

static const char *feature_level_name(D3D_FEATURE_LEVEL fl)
{
    switch (fl) {
    case D3D_FEATURE_LEVEL_11_1:
        return "11_1";
    case D3D_FEATURE_LEVEL_11_0:
        return "11_0";
    case D3D_FEATURE_LEVEL_10_1:
        return "10_1";
    case D3D_FEATURE_LEVEL_10_0:
        return "10_0";
    default:
        return "unknown";
    }
}

/* ---------- D3D11 setup ---------- */

static HRESULT create_device(Bench *b)
{
    static const D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0
    };
    D3D_DRIVER_TYPE type = b->warp ? D3D_DRIVER_TYPE_WARP : D3D_DRIVER_TYPE_HARDWARE;
    D3D_FEATURE_LEVEL got = D3D_FEATURE_LEVEL_10_0;
    HRESULT hr;

    /* Hardware failure is reported to the caller; there is no silent WARP fallback. */
    hr = D3D11CreateDevice(NULL, type, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                           levels, (UINT)(sizeof levels / sizeof levels[0]),
                           D3D11_SDK_VERSION, &b->dev, &got, &b->ctx);
    if (SUCCEEDED(hr)) {
        b->featureLevel = got;
    }
    return hr;
}

static HRESULT query_adapter(Bench *b)
{
    IDXGIDevice *dxgi = NULL;
    IDXGIAdapter *adapter = NULL;
    DXGI_ADAPTER_DESC desc;
    char name[512];
    HRESULT hr;

    memset(&desc, 0, sizeof desc);
    hr = ID3D11Device_QueryInterface(b->dev, &IID_IDXGIDevice, (void **)&dxgi);
    if (SUCCEEDED(hr)) {
        hr = IDXGIDevice_GetAdapter(dxgi, &adapter);
    }
    if (SUCCEEDED(hr)) {
        hr = IDXGIAdapter_GetDesc(adapter, &desc);
    }
    if (SUCCEEDED(hr)) {
        hr = IDXGIAdapter_GetParent(adapter, &IID_IDXGIFactory2, (void **)&b->factory);
    }
    if (SUCCEEDED(hr)) {
        if (!WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1,
                                 name, sizeof name, NULL, NULL)) {
            snprintf(name, sizeof name, "unknown");
        }
        emit(b, "adapter=%s\n", name);
        emit(b, "vendor_id=0x%04x\n", (unsigned)desc.VendorId);
        emit(b, "device_id=0x%04x\n", (unsigned)desc.DeviceId);
        emit(b, "dedicated_video_memory_mb=%llu\n",
             (unsigned long long)(desc.DedicatedVideoMemory / (1024ull * 1024ull)));
        emit(b, "shared_system_memory_mb=%llu\n",
             (unsigned long long)(desc.SharedSystemMemory / (1024ull * 1024ull)));
    }
    SAFE_RELEASE(adapter, IDXGIAdapter_Release);
    SAFE_RELEASE(dxgi, IDXGIDevice_Release);
    return hr;
}

static HRESULT create_swapchain(Bench *b)
{
    DXGI_SWAP_CHAIN_DESC1 sd;
    DXGI_SWAP_CHAIN_DESC sd0;
    IDXGISwapChain1 *s1 = NULL;
    HRESULT hr;

    memset(&sd, 0, sizeof sd);
    sd.Width = (UINT)b->width;
    sd.Height = (UINT)b->height;
    sd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sd.SampleDesc.Count = 1;
    sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sd.BufferCount = BUFFER_COUNT;
    sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    sd.Scaling = DXGI_SCALING_STRETCH;
    sd.AlphaMode = DXGI_ALPHA_MODE_UNSPECIFIED;

    hr = IDXGIFactory2_CreateSwapChainForHwnd(b->factory, (IUnknown *)b->dev,
                                              b->hwnd, &sd, NULL, NULL, &s1);
    if (SUCCEEDED(hr)) {
        b->swapEffect = "flip_discard";
        hr = IDXGISwapChain1_QueryInterface(s1, &IID_IDXGISwapChain,
                                            (void **)&b->swap);
        SAFE_RELEASE(s1, IDXGISwapChain1_Release);
        if (FAILED(hr)) {
            return hr;
        }
    } else {
        b->flipHr = hr;
        memset(&sd0, 0, sizeof sd0);
        sd0.BufferDesc.Width = (UINT)b->width;
        sd0.BufferDesc.Height = (UINT)b->height;
        sd0.BufferDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        sd0.SampleDesc.Count = 1;
        sd0.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        sd0.BufferCount = BUFFER_COUNT;
        sd0.OutputWindow = b->hwnd;
        sd0.Windowed = TRUE;
        sd0.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
        hr = IDXGIFactory2_CreateSwapChain(b->factory, (IUnknown *)b->dev,
                                           &sd0, &b->swap);
        if (FAILED(hr)) {
            return hr;
        }
        b->swapEffect = "discard";
    }

    IDXGIFactory2_MakeWindowAssociation(b->factory, b->hwnd,
                                        DXGI_MWA_NO_ALT_ENTER);
    return IDXGISwapChain_QueryInterface(b->swap, &IID_IDXGISwapChain3,
                                         (void **)&b->swap3);
}

static HRESULT create_rtvs(Bench *b)
{
    UINT i;

    /* D3D11 swap chains (DISCARD and FLIP_DISCARD) expose only buffer 0;
     * GetBuffer with a higher index returns DXGI_ERROR_INVALID_CALL. */
    for (i = 0; i < 1; ++i) {
        ID3D11Texture2D *tex = NULL;
        HRESULT hr = IDXGISwapChain_GetBuffer(b->swap, i, &IID_ID3D11Texture2D,
                                              (void **)&tex);

        if (FAILED(hr)) {
            return hr;
        }
        hr = ID3D11Device_CreateRenderTargetView(b->dev, (ID3D11Resource *)tex,
                                                 NULL, &b->rtv[i]);
        ID3D11Texture2D_Release(tex);
        if (FAILED(hr)) {
            return hr;
        }
    }
    return S_OK;
}

/* Compiles HLSL; on failure writes the compiler log to the result file. */
static HRESULT compile_hlsl(Bench *b, const char *src, const char *entry,
                            const char *target, ID3DBlob **blob)
{
    ID3DBlob *err = NULL;
    HRESULT hr = D3DCompile(src, strlen(src), "d3d11bench.hlsl", NULL, NULL,
                            entry, target,
                            D3DCOMPILE_ENABLE_STRICTNESS | D3DCOMPILE_OPTIMIZATION_LEVEL3,
                            0, blob, &err);

    if (FAILED(hr)) {
        emit(b, "shader_entry=%s\nshader_target=%s\nshader_error_begin\n",
             entry, target);
        if (err) {
            size_t n = ID3D10Blob_GetBufferSize(err);
            char *text = malloc(n + 1);

            if (text) {
                memcpy(text, ID3D10Blob_GetBufferPointer(err), n);
                text[n] = '\0';
                emit_raw(b, text);
                free(text);
            }
            ID3D10Blob_Release(err);
        }
        emit_raw(b, "\nshader_error_end\n");
    }
    return hr;
}

static HRESULT make_vertex_shader(Bench *b, const char *src, const char *entry,
                                  ID3D11VertexShader **out)
{
    ID3DBlob *blob = NULL;
    HRESULT hr = compile_hlsl(b, src, entry, "vs_4_0", &blob);

    if (SUCCEEDED(hr)) {
        hr = ID3D11Device_CreateVertexShader(b->dev, ID3D10Blob_GetBufferPointer(blob),
                                             ID3D10Blob_GetBufferSize(blob), NULL, out);
        ID3D10Blob_Release(blob);
    }
    return hr;
}

static HRESULT make_pixel_shader(Bench *b, const char *src, const char *entry,
                                 ID3D11PixelShader **out)
{
    ID3DBlob *blob = NULL;
    HRESULT hr = compile_hlsl(b, src, entry, "ps_4_0", &blob);

    if (SUCCEEDED(hr)) {
        hr = ID3D11Device_CreatePixelShader(b->dev, ID3D10Blob_GetBufferPointer(blob),
                                            ID3D10Blob_GetBufferSize(blob), NULL, out);
        ID3D10Blob_Release(blob);
    }
    return hr;
}

static HRESULT create_shaders(Bench *b)
{
    HRESULT hr = make_vertex_shader(b, kTrisHlsl, "VSMain", &b->vsTris);

    if (SUCCEEDED(hr)) {
        hr = make_pixel_shader(b, kTrisHlsl, "PSMain", &b->psSolid);
    }
    if (SUCCEEDED(hr)) {
        hr = make_vertex_shader(b, kFillHlsl, "VSFill", &b->vsFill);
    }
    if (SUCCEEDED(hr)) {
        hr = make_pixel_shader(b, kFillHlsl, "PSFill", &b->psFill);
    }
    return hr;
}

static HRESULT create_resources(Bench *b)
{
    D3D11_BUFFER_DESC bd;
    D3D11_BLEND_DESC bl;
    D3D11_QUERY_DESC qd;
    HRESULT hr;

    memset(&bd, 0, sizeof bd);
    bd.ByteWidth = 16;
    bd.Usage = D3D11_USAGE_DYNAMIC;
    bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    hr = ID3D11Device_CreateBuffer(b->dev, &bd, NULL, &b->cb);
    if (FAILED(hr)) {
        return hr;
    }

    memset(&bl, 0, sizeof bl);
    bl.RenderTarget[0].BlendEnable = TRUE;
    bl.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
    bl.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    bl.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    bl.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    bl.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_ZERO;
    bl.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    bl.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    hr = ID3D11Device_CreateBlendState(b->dev, &bl, &b->blend);
    if (FAILED(hr)) {
        return hr;
    }

    memset(&qd, 0, sizeof qd);
    qd.Query = D3D11_QUERY_EVENT;
    return ID3D11Device_CreateQuery(b->dev, &qd, &b->query);
}

static void setup_scene(Bench *b, int scene)
{
    ID3D11DeviceContext *c = b->ctx;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11BlendState *bs = NULL;
    ID3D11Buffer *cbs[1];
    D3D11_VIEWPORT vp;

    memset(&vp, 0, sizeof vp);
    vp.Width = (float)b->width;
    vp.Height = (float)b->height;
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;
    cbs[0] = b->cb;

    if (scene == SCENE_TRIS) {
        vs = b->vsTris;
        ps = b->psSolid;
    } else if (scene == SCENE_FILL) {
        vs = b->vsFill;
        ps = b->psFill;
        bs = b->blend;
    }

    ID3D11DeviceContext_RSSetViewports(c, 1, &vp);
    ID3D11DeviceContext_IASetInputLayout(c, NULL);
    ID3D11DeviceContext_IASetPrimitiveTopology(c, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(c, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(c, ps, NULL, 0);
    ID3D11DeviceContext_VSSetConstantBuffers(c, 0, 1, cbs);
    ID3D11DeviceContext_PSSetConstantBuffers(c, 0, 1, cbs);
    ID3D11DeviceContext_OMSetBlendState(c, bs, NULL, 0xffffffffu);
}

/* ---------- per-frame work ---------- */

/* Waits until the GPU has finished all submitted work. */
static HRESULT gpu_sync(Bench *b)
{
    double start;

    ID3D11DeviceContext_Flush(b->ctx);
    ID3D11DeviceContext_End(b->ctx, (ID3D11Asynchronous *)b->query);
    start = now_s(b);
    for (;;) {
        HRESULT hr = ID3D11DeviceContext_GetData(b->ctx,
                                                 (ID3D11Asynchronous *)b->query,
                                                 NULL, 0, 0);
        if (hr == S_OK) {
            return S_OK;
        }
        if (FAILED(hr)) {
            b->failedCall = "query_GetData";
            return hr;
        }
        if (now_s(b) - start > SYNC_TIMEOUT_SECONDS) {
            b->failedCall = "gpu_sync_timeout";
            return E_FAIL;
        }
        Sleep(0);
    }
}

static HRESULT draw_frame(Bench *b, int scene, double t)
{
    ID3D11DeviceContext *c = b->ctx;
    /* In D3D11 only buffer 0 is accessible; the runtime rotates it on Present. */
    ID3D11RenderTargetView *rtv = b->rtv[0];
    HRESULT hr = S_OK;

    ID3D11DeviceContext_OMSetRenderTargets(c, 1, &rtv, NULL);

    if (scene == SCENE_PRESENT) {
        float clear[4];
        float phase = (float)((unsigned)(t * 60.0) & 255u) / 255.0f;

        clear[0] = phase;
        clear[1] = 0.2f;
        clear[2] = 1.0f - phase;
        clear[3] = 1.0f;
        ID3D11DeviceContext_ClearRenderTargetView(c, rtv, clear);
    } else {
        D3D11_MAPPED_SUBRESOURCE m;
        float params[4];

        params[0] = (float)(t * 0.7);
        params[1] = (float)b->width / (float)b->height;
        params[2] = (float)t;
        params[3] = (float)b->fillQuads;

        memset(&m, 0, sizeof m);
        hr = ID3D11DeviceContext_Map(c, (ID3D11Resource *)b->cb, 0,
                                     D3D11_MAP_WRITE_DISCARD, 0, &m);
        if (FAILED(hr)) {
            b->failedCall = "Map";
            return hr;
        }
        memcpy(m.pData, params, sizeof params);
        ID3D11DeviceContext_Unmap(c, (ID3D11Resource *)b->cb, 0);

        if (scene == SCENE_TRIS) {
            ID3D11DeviceContext_DrawInstanced(c, 3, TRIS_INSTANCES, 0, 0);
        } else {
            ID3D11DeviceContext_DrawInstanced(c, 6, (UINT)b->fillQuads, 0, 0);
        }
    }

    hr = IDXGISwapChain_Present(b->swap, 0, 0);
    if (FAILED(hr)) {
        b->failedCall = "Present";
    }
    return hr;
}

static int runtime_fail(Bench *b, const char *where, HRESULT hr)
{
    if (b->dev) {
        HRESULT removed = ID3D11Device_GetDeviceRemovedReason(b->dev);

        emit(b, "device_removed_reason=0x%08lx\n", (unsigned long)removed);
    }
    emit(b, "failed_at=%s\n", where);
    emit(b, "failed_call=%s\n", b->failedCall ? b->failedCall : "unknown");
    return finish_fail(b, "render_failed", hr, EXIT_RUNTIME);
}

static int run_scene(Bench *b, int scene)
{
    Samples s;
    HRESULT hr;
    double t0, t1, cpu0, cpu1, lastTitle, a, z, elapsed, fps;
    double median = 0.0, p95 = 0.0, cpuRatio = 0.0;
    size_t windowFrames = 0;
    size_t n;
    size_t *buckets = NULL;
    size_t nb = 0;
    size_t sec;
    size_t whole;
    HRESULT removed;
    int rc = EXIT_OK;
    const char *key = kSceneKey[scene];

    memset(&s, 0, sizeof s);
    setup_scene(b, scene);

    /* Warm-up: rendered but not recorded. */
    t0 = now_s(b);
    while (now_s(b) - t0 < WARMUP_SECONDS) {
        hr = draw_frame(b, scene, now_s(b) - b->benchStart);
        if (FAILED(hr)) {
            rc = runtime_fail(b, key, hr);
            goto done;
        }
        if (!pump()) {
            rc = finish_fail(b, "aborted", E_ABORT, EXIT_ABORTED);
            goto done;
        }
    }
    hr = gpu_sync(b);
    if (FAILED(hr)) {
        rc = runtime_fail(b, key, hr);
        goto done;
    }

    /* Measured window. Timeline buckets count frames by completion time, bucket k = [k, k+1) seconds. */
    if (b->timeline) {
        nb = (size_t)b->seconds + TIMELINE_SLACK_BUCKETS;
        buckets = calloc(nb, sizeof *buckets);
        if (!buckets) {
            rc = finish_fail(b, "out_of_memory", E_OUTOFMEMORY, EXIT_RUNTIME);
            goto done;
        }
    }
    cpu0 = process_cpu_seconds();
    t0 = now_s(b);
    lastTitle = t0;
    do {
        a = now_s(b);
        hr = draw_frame(b, scene, a - b->benchStart);
        if (FAILED(hr)) {
            rc = runtime_fail(b, key, hr);
            goto done;
        }
        z = now_s(b);
        if (!push_sample(&s, (z - a) * 1000.0)) {
            rc = finish_fail(b, "out_of_memory", E_OUTOFMEMORY, EXIT_RUNTIME);
            goto done;
        }
        if (buckets) {
            size_t k = (size_t)(z - t0);

            if (k < nb) {
                ++buckets[k];
            }
        }
        ++windowFrames;
        if (z - lastTitle >= TITLE_INTERVAL_SECONDS) {
            set_title(b, scene, (double)windowFrames / (z - lastTitle));
            lastTitle = z;
            windowFrames = 0;
        }
        if (!pump()) {
            rc = finish_fail(b, "aborted", E_ABORT, EXIT_ABORTED);
            goto done;
        }
    } while (now_s(b) - t0 < b->seconds);

    hr = gpu_sync(b);
    if (FAILED(hr)) {
        rc = runtime_fail(b, key, hr);
        goto done;
    }
    t1 = now_s(b);
    cpu1 = process_cpu_seconds();

    n = s.count;
    elapsed = t1 - t0;
    fps = elapsed > 0.0 ? (double)n / elapsed : 0.0;
    cpuRatio = elapsed > 0.0 ? (cpu1 - cpu0) / elapsed : 0.0;
    if (n > 0) {
        size_t rank = (n * 95 + 99) / 100;

        qsort(s.ms, n, sizeof *s.ms, cmp_double);
        median = (n & 1) ? s.ms[n / 2] : 0.5 * (s.ms[n / 2 - 1] + s.ms[n / 2]);
        p95 = s.ms[rank - 1];
    }

    emit(b, "scene.%s.frames=%llu\n", key, (unsigned long long)n);
    emit(b, "scene.%s.seconds=%.3f\n", key, elapsed);
    emit(b, "scene.%s.fps=%.2f\n", key, fps);
    emit(b, "scene.%s.median_ms=%.4f\n", key, median);
    emit(b, "scene.%s.p95_ms=%.4f\n", key, p95);
    emit(b, "scene.%s.cpu_ratio=%.3f\n", key, cpuRatio);
    if (buckets) {
        /* Only whole seconds that have fully elapsed are reported. */
        whole = (size_t)elapsed;
        for (sec = 0; sec < whole && sec < nb; ++sec) {
            emit(b, "scene.%s.t%02u=%llu\n", key, (unsigned)sec,
                 (unsigned long long)buckets[sec]);
        }
    }
    emit(b, "scene.%s.end_tick_ms=%llu\n", key, (unsigned long long)GetTickCount64());
    removed = ID3D11Device_GetDeviceRemovedReason(b->dev);
    if (removed != S_OK) {
        emit(b, "scene.%s.device_removed_reason=0x%08lx\n", key, (unsigned long)removed);
    }
    flush_all(b);

done:
    free(buckets);
    free(s.ms);
    return rc;
}

/* ---------- main flow ---------- */

static int bench_main(Bench *b)
{
    HRESULT hr;
    SYSTEMTIME st;
    int scene;
    int first = 1;

    GetLocalTime(&st);
    emit(b, "run_started=%04d-%02d-%02dT%02d:%02d:%02d\n",
         st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    emit_local_time(b, "start_time");
    emit(b, "tick_ms_start=%llu\n", (unsigned long long)GetTickCount64());
    emit(b, "run_mode=%s\n", b->warp ? "warp" : "hardware");
    emit(b, "process_arch=%s\n", PROCESS_ARCH);
    report_native_machine(b);
    report_os_version(b);
    emit(b, "width=%d\nheight=%d\nseconds_per_scene=%.2f\n",
         b->width, b->height, b->seconds);
    emit(b, "fill_quads=%d\ntimeline=%d\nscenes=", b->fillQuads, b->timeline);
    for (scene = 0; scene < SCENE_COUNT; ++scene) {
        if (b->sceneOn[scene]) {
            emit(b, "%s%s", first ? "" : ",", kSceneKey[scene]);
            first = 0;
        }
    }
    emit(b, "\n");
    flush_all(b);

    b->benchStart = now_s(b);

    if (!create_window(b)) {
        return finish_fail(b, "window_failed", E_FAIL, EXIT_RUNTIME);
    }

    hr = create_device(b);
    if (FAILED(hr)) {
        return finish_fail(b, "device_create_failed", hr, EXIT_DEVICE);
    }
    emit(b, "feature_level=%s\n", feature_level_name(b->featureLevel));

    hr = query_adapter(b);
    if (FAILED(hr)) {
        return finish_fail(b, "adapter_query_failed", hr, EXIT_DEVICE);
    }

    hr = create_swapchain(b);
    if (FAILED(hr)) {
        return finish_fail(b, "swapchain_failed", hr, EXIT_SWAPCHAIN);
    }
    emit(b, "swap_effect=%s\n", b->swapEffect);
    if (b->flipHr != 0) {
        emit(b, "swap_flip_hresult=0x%08lx\n", (unsigned long)b->flipHr);
    }
    flush_all(b);

    hr = create_rtvs(b);
    if (FAILED(hr)) {
        return finish_fail(b, "rtv_failed", hr, EXIT_SWAPCHAIN);
    }

    hr = create_shaders(b);
    if (FAILED(hr)) {
        return finish_fail(b, "shader_compile_failed", hr, EXIT_SHADER);
    }

    hr = create_resources(b);
    if (FAILED(hr)) {
        return finish_fail(b, "resource_create_failed", hr, EXIT_DEVICE);
    }

    for (scene = 0; scene < SCENE_COUNT; ++scene) {
        int rc;

        if (!b->sceneOn[scene]) {
            continue;
        }
        rc = run_scene(b, scene);
        if (rc != EXIT_OK) {
            return rc;
        }
    }

    emit_local_time(b, "end_time");
    emit(b, "status=ok\n");
    flush_all(b);
    return EXIT_OK;
}

static void cleanup(Bench *b)
{
    int i;

    if (b->ctx) {
        ID3D11DeviceContext_ClearState(b->ctx);
    }
    SAFE_RELEASE(b->query, ID3D11Query_Release);
    SAFE_RELEASE(b->blend, ID3D11BlendState_Release);
    SAFE_RELEASE(b->cb, ID3D11Buffer_Release);
    SAFE_RELEASE(b->psFill, ID3D11PixelShader_Release);
    SAFE_RELEASE(b->vsFill, ID3D11VertexShader_Release);
    SAFE_RELEASE(b->psSolid, ID3D11PixelShader_Release);
    SAFE_RELEASE(b->vsTris, ID3D11VertexShader_Release);
    for (i = 0; i < BUFFER_COUNT; ++i) {
        SAFE_RELEASE(b->rtv[i], ID3D11RenderTargetView_Release);
    }
    SAFE_RELEASE(b->swap3, IDXGISwapChain3_Release);
    SAFE_RELEASE(b->swap, IDXGISwapChain_Release);
    SAFE_RELEASE(b->factory, IDXGIFactory2_Release);
    SAFE_RELEASE(b->ctx, ID3D11DeviceContext_Release);
    SAFE_RELEASE(b->dev, ID3D11Device_Release);
    if (b->hwnd) {
        DestroyWindow(b->hwnd);
        b->hwnd = NULL;
    }
    if (b->out) {
        fclose(b->out);
        b->out = NULL;
    }
}

int wmain(int argc, wchar_t **argv)
{
    Bench b;
    const wchar_t *outArg = NULL;
    int rc;
    int scene;

    memset(&b, 0, sizeof b);
    b.width = 1280;
    b.height = 720;
    b.seconds = DEFAULT_SECONDS;
    b.fillQuads = FILL_QUADS_DEFAULT;
    for (scene = 0; scene < SCENE_COUNT; ++scene) {
        b.sceneOn[scene] = 1;
    }

    if (!parse_args(&b, argc, argv, &outArg)) {
        return EXIT_USAGE;
    }
    QueryPerformanceFrequency(&b.freq);
    if (!open_output(&b, outArg)) {
        return EXIT_USAGE;
    }

    rc = bench_main(&b);
    cleanup(&b);
    return rc;
}
