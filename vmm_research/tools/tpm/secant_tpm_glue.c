/*
 * secant_tpm_glue.c: Secant's platform layer and C API over the TPM 2.0 reference
 * implementation (v1.83r1).
 *
 * It replaces two reference files, which are left out of the build
 * (TPM_SKIP_PLATFORM="NVMem Entropy" in build-tpm.sh):
 *  - Platform/src/NVMem.c: NV is memory only (no NVChip file, no in-place writes).
 *    The image is changed in RAM; the host saves it atomically.
 *  - Platform/src/Entropy.c: _plat__GetEntropy uses arc4random_buf (the reference uses rand()).
 * The clock (Clock.c) and the rest of Platform/src are used as they are.
 */

#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "Platform.h"
#include "secant_tpm.h"

/* TPM_Manufacture is declared in the reference's private headers; declared here
 * only for the two values this file uses. */
int TPM_Manufacture(int firstTime);
#define SECANT_MANUF_OK 0

#define SECANT_CMD_MAX 4096
#define SECANT_RSP_MAX 4096

/* State of this glue layer. */
static unsigned char s_committed[NV_MEMORY_SIZE];  /* image at the last commit */
static uint64_t      s_generation     = 0;
static int           s_needsManufact  = FALSE;
static int           s_initialised    = FALSE;
static int           s_powered        = FALSE;

/* ---- Platform: NV (memory only) ----------------------------------------- */

LIB_EXPORT int _plat__NVEnable(void* platParameter, size_t paramSize)
{
    NOT_REFERENCED(platParameter);
    NOT_REFERENCED(paramSize);
    s_NV_unrecoverable = FALSE;
    s_NV_recoverable   = FALSE;
    s_NvIsAvailable    = TRUE;
    return 0;
}

LIB_EXPORT void _plat__NVDisable(void* platParameter, size_t paramSize)
{
    NOT_REFERENCED(paramSize);
    // A non-zero parameter deletes the NV contents, as the reference does for the file.
    if((intptr_t)platParameter != 0)
    {
        memset(s_NV, 0xff, NV_MEMORY_SIZE);
    }
    s_NvIsAvailable = FALSE;
}

LIB_EXPORT int _plat__GetNvReadyState(void)
{
    return s_NvIsAvailable ? NV_READY : NV_WRITEFAILURE;
}

LIB_EXPORT int _plat__NvMemoryRead(unsigned int startOffset, unsigned int size, void* data)
{
    assert(startOffset + size <= NV_MEMORY_SIZE);
    if(startOffset + size <= NV_MEMORY_SIZE)
    {
        memcpy(data, &s_NV[startOffset], size);
        return TRUE;
    }
    return FALSE;
}

LIB_EXPORT int _plat__NvGetChangedStatus(unsigned int startOffset, unsigned int size, void* data)
{
    assert(startOffset + size <= NV_MEMORY_SIZE);
    if(startOffset + size <= NV_MEMORY_SIZE)
    {
        return (memcmp(&s_NV[startOffset], data, size) != 0);
    }
    return NV_INVALID_LOCATION;
}

LIB_EXPORT int _plat__NvMemoryWrite(unsigned int startOffset, unsigned int size, void* data)
{
    assert(startOffset + size <= NV_MEMORY_SIZE);
    if(startOffset + size <= NV_MEMORY_SIZE)
    {
        memcpy(&s_NV[startOffset], data, size);
        return TRUE;
    }
    return FALSE;
}

LIB_EXPORT int _plat__NvMemoryClear(unsigned int startOffset, unsigned int size)
{
    assert(startOffset + size <= NV_MEMORY_SIZE);
    if(startOffset + size <= NV_MEMORY_SIZE)
    {
        memset(&s_NV[startOffset], 0xff, size);  // erase state is all 1s
        return TRUE;
    }
    return FALSE;
}

LIB_EXPORT int _plat__NvMemoryMove(unsigned int sourceOffset, unsigned int destOffset,
                                   unsigned int size)
{
    assert(sourceOffset + size <= NV_MEMORY_SIZE);
    assert(destOffset + size <= NV_MEMORY_SIZE);
    if(sourceOffset + size <= NV_MEMORY_SIZE && destOffset + size <= NV_MEMORY_SIZE)
    {
        memmove(&s_NV[destOffset], &s_NV[sourceOffset], size);
        return TRUE;
    }
    return FALSE;
}

// Commit: the image is already in RAM. The generation moves only when the bytes changed.
LIB_EXPORT int _plat__NvCommit(void)
{
    if(memcmp(s_committed, s_NV, NV_MEMORY_SIZE) != 0)
    {
        memcpy(s_committed, s_NV, NV_MEMORY_SIZE);
        s_generation++;
    }
    return 0;
}

LIB_EXPORT void _plat__TearDown(void)
{
}

LIB_EXPORT void _plat__SetNvAvail(void)
{
    s_NvIsAvailable = TRUE;
}

LIB_EXPORT void _plat__ClearNvAvail(void)
{
    s_NvIsAvailable = FALSE;
}

LIB_EXPORT int _plat__NVNeedsManufacture(void)
{
    return s_needsManufact;
}

/* ---- Platform: entropy ---------------------------------------------------- */

LIB_EXPORT int32_t _plat__GetEntropy(unsigned char* entropy, uint32_t amount)
{
    if(amount == 0)
    {
        return 0;  // no seeding needed: arc4random_buf is seeded by the system
    }
    arc4random_buf(entropy, amount);
    return (int32_t)amount;
}

/* ---- C API ------------------------------------------------------------------ */

int secant_tpm_init(const uint8_t* nv, size_t nvLen)
{
    if(nv != NULL && nvLen != NV_MEMORY_SIZE)
    {
        return SECANT_TPM_ERR_SIZE;
    }
    if(s_powered)
    {
        _plat__Signal_PowerOff();
        s_powered = FALSE;
    }
    s_initialised = FALSE;

    // Erase state first, then take the image if there is one.
    memset(s_NV, 0xff, NV_MEMORY_SIZE);
    if(nv != NULL)
    {
        memcpy(s_NV, nv, NV_MEMORY_SIZE);
    }
    memcpy(s_committed, s_NV, NV_MEMORY_SIZE);
    s_generation    = 0;
    s_needsManufact = (nv == NULL);

    if(_plat__NVEnable(NULL, 0) != 0)
    {
        return SECANT_TPM_ERR_NV;
    }
    if(s_needsManufact && TPM_Manufacture(TRUE) != SECANT_MANUF_OK)
    {
        _plat__NVDisable(NULL, 0);
        return SECANT_TPM_ERR_MANUFACTURE;
    }
    _plat__NVDisable(NULL, 0);
    s_initialised = TRUE;
    return SECANT_TPM_OK;
}

int secant_tpm_power_on(void)
{
    if(!s_initialised)
    {
        return SECANT_TPM_ERR_NOT_READY;
    }
    _plat__Signal_PowerOn();
    _plat__SetNvAvail();
    _plat__Signal_Reset();  // runs _TPM_Init
    s_powered = TRUE;
    return SECANT_TPM_OK;
}

int secant_tpm_power_off(void)
{
    if(s_powered)
    {
        _plat__Signal_PowerOff();
        s_powered = FALSE;
    }
    return SECANT_TPM_OK;
}

uint32_t secant_tpm_execute(uint8_t locality, const uint8_t* cmd, uint32_t cmdLen,
                            uint8_t* rsp, uint32_t rspCap)
{
    static unsigned char reqBuf[SECANT_CMD_MAX];
    static unsigned char rspBuf[SECANT_RSP_MAX];
    unsigned char*       rspPtr = rspBuf;
    uint32_t             rspSize = SECANT_RSP_MAX;
    uint32_t             n;

    if(!s_powered || cmdLen == 0 || cmdLen > SECANT_CMD_MAX)
    {
        return 0;
    }
    memcpy(reqBuf, cmd, cmdLen);
    _plat__LocalitySet(locality);
    _plat__RunCommand(cmdLen, reqBuf, &rspSize, &rspPtr);

    n = (rspSize < rspCap) ? rspSize : rspCap;
    if(n > 0)
    {
        memcpy(rsp, rspPtr, n);
    }
    return rspSize;
}

size_t secant_tpm_nv_size(void)
{
    return NV_MEMORY_SIZE;
}

int secant_tpm_nv_copy(uint8_t* out, size_t cap)
{
    if(cap < NV_MEMORY_SIZE)
    {
        return -1;
    }
    memcpy(out, s_NV, NV_MEMORY_SIZE);
    return 0;
}

uint64_t secant_tpm_nv_generation(void)
{
    return s_generation;
}
