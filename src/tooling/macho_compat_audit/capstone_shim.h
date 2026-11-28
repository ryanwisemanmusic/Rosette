#ifndef ROSETTE_MACHO_CAPSTONE_SHIM_H
#define ROSETTE_MACHO_CAPSTONE_SHIM_H

#include <stddef.h>
#include <stdint.h>

typedef struct RosetteCapstoneDecoder RosetteCapstoneDecoder;

typedef struct RosetteCapstoneInstruction {
    uint64_t address;
    uint32_t direct_target;
    uint8_t size;
    uint8_t valid;
    uint8_t flow;
    uint8_t direct;
    uint8_t bytes[15];
    char mnemonic[32];
    char operands[160];
} RosetteCapstoneInstruction;

enum {
    ROSETTE_FLOW_NONE = 0,
    ROSETTE_FLOW_CALL = 1,
    ROSETTE_FLOW_CONDITIONAL_JUMP = 2,
    ROSETTE_FLOW_UNCONDITIONAL_JUMP = 3,
    ROSETTE_FLOW_RETURN = 4,
    ROSETTE_FLOW_STOP = 5,
};

RosetteCapstoneDecoder *rosette_capstone_open(void);
void rosette_capstone_close(RosetteCapstoneDecoder *decoder);
int rosette_capstone_reset(
    RosetteCapstoneDecoder *decoder,
    const uint8_t *code,
    size_t size,
    uint64_t address);
/* Returns 1 for an instruction or an invalid one-byte sequence, 0 at EOF. */
int rosette_capstone_next(
    RosetteCapstoneDecoder *decoder,
    RosetteCapstoneInstruction *instruction);

#endif
