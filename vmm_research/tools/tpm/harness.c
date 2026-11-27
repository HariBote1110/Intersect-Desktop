/*
 * harness.c: host check for the TPM 2.0 reference library (libsecanttpm.a).
 *
 * The harness does what an embedder must do, in the order the reference
 * simulator uses (Simulator/src/TPMCmds.c and TPMCmdp.c):
 *   1. _plat__NVEnable (opens the NV file "NVChip" in the current directory);
 *   2. TPM_Manufacture(MANUF_FIRST_TIME) when the NV file is new;
 *   3. _plat__NVDisable(NULL, 0) (close the file, keep the contents);
 *   4. _plat__Signal_PowerOn and _plat__Signal_Reset (this calls _TPM_Init);
 *   5. send commands through _plat__LocalitySet and _plat__RunCommand.
 *
 * Commands are built by hand: TPM_ST_NO_SESSIONS headers, big-endian fields.
 * Every response code is printed. The exit status is non-zero on any failure.
 */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include <TpmConfiguration/TpmBuildSwitches.h>
#include <platform_interface/tpm_to_platform_interface.h>
#include <platform_interface/prototypes/Manufacture_fp.h>
#include <Platform/prototypes/platform_public_interface.h>

/* Values from the TCG TPM 2.0 spec (checked against TpmTypes.h in the reference). */
#define HDR_TAG_NO_SESSIONS 0x8001u
#define CC_STARTUP          0x00000144u
#define CC_GETRANDOM        0x0000017Bu
#define CC_GETCAPABILITY    0x0000017Au
#define SU_CLEAR            0x0000u
#define CAP_PCRS            0x00000005u
#define H_ALG_SHA1            0x0004u
#define H_ALG_SHA256          0x000Bu
#define H_ALG_SHA384          0x000Cu
#define H_ALG_SHA512          0x000Du
#define RC_SUCCESS          0x000u

#define RSP_MAX 4096u

static uint8_t  rsp[RSP_MAX];
static int      failures = 0;

static void put16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static uint16_t get16(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static uint32_t get32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static const char *alg_name(uint16_t alg)
{
    switch(alg)
    {
        case H_ALG_SHA1:
            return "SHA1";
        case H_ALG_SHA256:
            return "SHA256";
        case H_ALG_SHA384:
            return "SHA384";
        case H_ALG_SHA512:
            return "SHA512";
        default:
            return "?";
    }
}

/* Sends one command. Returns the response size, or 0 on a transport error.
 * Prints the response code and counts a failure when it is not TPM_RC_SUCCESS. */
static uint32_t send_command(const char *name, uint8_t *cmd, uint32_t cmdSize)
{
    uint32_t rspSize = RSP_MAX;
    uint8_t *rspPtr  = rsp;
    uint32_t rc;

    _plat__LocalitySet(0);
    _plat__RunCommand(cmdSize, cmd, &rspSize, &rspPtr);

    if(rspSize < 10)
    {
        printf("%-18s response too short (%u bytes)  FAIL\n", name, rspSize);
        failures++;
        return 0;
    }
    rc = get32(rspPtr + 6);
    printf("%-18s rsp %4u bytes  rc=0x%03X %s\n", name, rspSize, rc,
           rc == RC_SUCCESS ? "TPM_RC_SUCCESS" : "FAIL");
    if(rc != RC_SUCCESS)
    {
        failures++;
        return 0;
    }
    return rspSize;
}

static void check(int ok, const char *what)
{
    if(!ok)
    {
        printf("CHECK FAILED: %s\n", what);
        failures++;
    }
}

/* TPM2_Startup(TPM_SU_CLEAR): header(10) + startupType(2) = 12 bytes. */
static void test_startup(void)
{
    uint8_t cmd[12];
    put16(cmd + 0, HDR_TAG_NO_SESSIONS);
    put32(cmd + 2, 12);
    put32(cmd + 6, CC_STARTUP);
    put16(cmd + 10, SU_CLEAR);
    send_command("Startup(CLEAR)", cmd, sizeof(cmd));
}

/* TPM2_GetRandom(16): header(10) + bytesRequested(2) = 12 bytes.
 * Response: header(10) + TPM2B_DIGEST (size(2) + bytes). */
static void test_getrandom(void)
{
    uint8_t  cmd[12];
    uint32_t n;
    uint16_t len;
    int      nonzero = 0;

    put16(cmd + 0, HDR_TAG_NO_SESSIONS);
    put32(cmd + 2, 12);
    put32(cmd + 6, CC_GETRANDOM);
    put16(cmd + 10, 16);
    n = send_command("GetRandom(16)", cmd, sizeof(cmd));
    if(n == 0)
        return;

    check(n == 10 + 2 + 16, "GetRandom response length is 28 bytes");
    len = get16(rsp + 10);
    check(len == 16, "GetRandom returns 16 bytes");
    printf("  random bytes (%u): ", len);
    for(uint16_t i = 0; i < len && 12 + i < n; i++)
    {
        printf("%02x", rsp[12 + i]);
        nonzero |= rsp[12 + i];
    }
    printf("\n");
    check(nonzero != 0, "GetRandom output is not all zero");
}

/* TPM2_GetCapability(TPM_CAP_PCRS, property 0, count 1):
 * header(10) + capability(4) + property(4) + propertyCount(4) = 22 bytes.
 * Response: header(10) + moreData(1) + capability(4) + count(4) + selections.
 * Each selection: hash(2) + sizeofSelect(1) + pcrSelect[sizeofSelect]. */
static void test_getcapability_pcrs(void)
{
    uint8_t  cmd[22];
    uint32_t n;
    uint32_t cap, count;
    uint32_t off = 19;
    int      sha256 = 0;

    put16(cmd + 0, HDR_TAG_NO_SESSIONS);
    put32(cmd + 2, 22);
    put32(cmd + 6, CC_GETCAPABILITY);
    put32(cmd + 10, CAP_PCRS);
    put32(cmd + 14, 0);
    put32(cmd + 18, 1);
    n = send_command("GetCapability(PCRS)", cmd, sizeof(cmd));
    if(n == 0)
        return;

    cap   = get32(rsp + 11);
    count = get32(rsp + 15);
    check(cap == CAP_PCRS, "GetCapability returns TPM_CAP_PCRS");
    printf("  PCR banks: %u\n", count);
    for(uint32_t b = 0; b < count; b++)
    {
        uint16_t hash;
        uint8_t  sizeofSelect;
        if(off + 3 > n)
        {
            printf("  truncated selection list\n");
            failures++;
            return;
        }
        hash         = get16(rsp + off);
        sizeofSelect = rsp[off + 2];
        off += 3;
        if(off + sizeofSelect > n)
        {
            printf("  truncated bitmap\n");
            failures++;
            return;
        }
        printf("  bank %u: %-6s (0x%04X) bitmap %u bytes, PCRs:", b, alg_name(hash), hash,
               sizeofSelect);
        for(uint32_t byte = 0; byte < sizeofSelect; byte++)
            for(uint32_t bit = 0; bit < 8; bit++)
                if(rsp[off + byte] & (1u << bit))
                    printf(" %u", byte * 8 + bit);
        printf("\n");
        if(hash == H_ALG_SHA256)
            sha256 = 1;
        off += sizeofSelect;
    }
    check(sha256, "a SHA256 PCR bank is listed");
}

int main(void)
{
    int nv;
    int manuf;

    nv = _plat__NVEnable(NULL, 0);
    printf("_plat__NVEnable -> %d\n", nv);
    if(nv < 0)
    {
        printf("NV enable failed\n");
        return 1;
    }

    if(_plat__NVNeedsManufacture())
    {
        manuf = TPM_Manufacture(MANUF_FIRST_TIME);
        printf("TPM_Manufacture(FIRST_TIME) -> %d%s\n", manuf,
               manuf == MANUF_OK ? " (MANUF_OK)" : "");
        if(manuf != MANUF_OK)
            return 1;
    }
    else
    {
        printf("NV image already manufactured; reusing NVChip\n");
    }

    _plat__NVDisable(NULL, 0);
    _plat__Signal_PowerOn();
    _plat__Signal_Reset();
    printf("power on + reset (_TPM_Init) done\n");

    test_startup();
    test_getrandom();
    test_getcapability_pcrs();

    if(failures)
    {
        printf("RESULT: %d failure(s)\n", failures);
        return 1;
    }
    printf("RESULT: all commands returned TPM_RC_SUCCESS (0x000)\n");
    return 0;
}
