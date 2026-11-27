/*
 * secant_tpm.h: the C API of the Secant TPM engine (TPM 2.0 reference v1.83r1).
 *
 * One TPM per process: the reference implementation keeps its state in globals.
 * The NV state lives in memory. The host loads it with secant_tpm_init() and
 * saves it with secant_tpm_nv_copy().
 *
 * Call order: secant_tpm_init -> secant_tpm_power_on -> secant_tpm_execute ...
 * -> secant_tpm_power_off. Calls are not thread safe; the Swift side serialises them.
 */
#ifndef SECANT_TPM_H
#define SECANT_TPM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Return codes (0 is success). */
#define SECANT_TPM_OK                 0
#define SECANT_TPM_ERR_SIZE          (-1)  /* NV image is not secant_tpm_nv_size() bytes */
#define SECANT_TPM_ERR_NV            (-2)  /* NV could not be enabled */
#define SECANT_TPM_ERR_MANUFACTURE   (-3)  /* TPM_Manufacture failed */
#define SECANT_TPM_ERR_NOT_READY     (-4)  /* secant_tpm_init has not succeeded */

/*
 * Loads the NV image, or manufactures a fresh TPM when nv is NULL.
 * nvLen must equal secant_tpm_nv_size() when nv is not NULL.
 * Leaves the TPM powered off; call secant_tpm_power_on next.
 */
int secant_tpm_init(const uint8_t *nv, size_t nvLen);

/* Powers the TPM on and resets it (the TPM then needs TPM2_Startup). */
int secant_tpm_power_on(void);

/* Powers the TPM off. NV stays in memory. */
int secant_tpm_power_off(void);

/*
 * Runs one command. rsp receives at most rspCap bytes.
 * Returns the full response length (0 if the TPM is not powered on, or cmdLen
 * exceeds 4096). Commands are at most 4096 bytes; responses are at most 4096 bytes.
 */
uint32_t secant_tpm_execute(uint8_t locality, const uint8_t *cmd, uint32_t cmdLen,
                            uint8_t *rsp, uint32_t rspCap);

/* Size in bytes of the NV image (NV_MEMORY_SIZE). */
size_t secant_tpm_nv_size(void);

/* Copies the current NV image into out. Returns 0, or -1 if cap is too small. */
int secant_tpm_nv_copy(uint8_t *out, size_t cap);

/* Bumped every time a commit changes the NV image. */
uint64_t secant_tpm_nv_generation(void);

#ifdef __cplusplus
}
#endif

#endif /* SECANT_TPM_H */
