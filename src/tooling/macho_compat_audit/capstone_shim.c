#include "capstone_shim.h"

#include <capstone/capstone.h>
#include <capstone/x86.h>
#include <stdlib.h>
#include <string.h>

struct RosetteCapstoneDecoder {
    csh handle;
    cs_insn *instruction;
    const uint8_t *base;
    const uint8_t *cursor;
    size_t remaining;
    uint64_t address;
};

static int is_unconditional_jump(const char *mnemonic) {
    return strcmp(mnemonic, "jmp") == 0 || strcmp(mnemonic, "ljmp") == 0;
}

static int is_stop_mnemonic(const char *mnemonic) {
    return strcmp(mnemonic, "int") == 0 || strcmp(mnemonic, "int1") == 0 ||
           strcmp(mnemonic, "int3") == 0 || strcmp(mnemonic, "into") == 0 ||
           strcmp(mnemonic, "syscall") == 0 || strcmp(mnemonic, "sysenter") == 0 ||
           strcmp(mnemonic, "hlt") == 0 || strcmp(mnemonic, "ud2") == 0;
}

RosetteCapstoneDecoder *rosette_capstone_open(void) {
    RosetteCapstoneDecoder *decoder = (RosetteCapstoneDecoder *)calloc(1, sizeof(*decoder));
    if (decoder == NULL) return NULL;
    if (cs_open(CS_ARCH_X86, CS_MODE_32, &decoder->handle) != CS_ERR_OK) {
        free(decoder);
        return NULL;
    }
    if (cs_option(decoder->handle, CS_OPT_DETAIL, CS_OPT_ON) != CS_ERR_OK) {
        cs_close(&decoder->handle);
        free(decoder);
        return NULL;
    }
    decoder->instruction = cs_malloc(decoder->handle);
    if (decoder->instruction == NULL) {
        cs_close(&decoder->handle);
        free(decoder);
        return NULL;
    }
    return decoder;
}

void rosette_capstone_close(RosetteCapstoneDecoder *decoder) {
    if (decoder == NULL) return;
    if (decoder->instruction != NULL) cs_free(decoder->instruction, 1);
    if (decoder->handle != 0) cs_close(&decoder->handle);
    free(decoder);
}

int rosette_capstone_reset(
    RosetteCapstoneDecoder *decoder,
    const uint8_t *code,
    size_t size,
    uint64_t address) {
    if (decoder == NULL || (code == NULL && size != 0)) return 0;
    decoder->base = code;
    decoder->cursor = code;
    decoder->remaining = size;
    decoder->address = address;
    return 1;
}

int rosette_capstone_next(
    RosetteCapstoneDecoder *decoder,
    RosetteCapstoneInstruction *out) {
    if (decoder == NULL || out == NULL || decoder->remaining == 0) return 0;
    memset(out, 0, sizeof(*out));

    const uint8_t *before = decoder->cursor;
    size_t before_remaining = decoder->remaining;
    uint64_t before_address = decoder->address;
    if (!cs_disasm_iter(decoder->handle, &decoder->cursor, &decoder->remaining,
                        &decoder->address, decoder->instruction)) {
        out->address = before_address;
        out->size = 1;
        out->bytes[0] = before[0];
        out->valid = 0;
        decoder->cursor = before + 1;
        decoder->remaining = before_remaining - 1;
        decoder->address = before_address + 1;
        return 1;
    }

    const cs_insn *insn = decoder->instruction;
    out->address = insn->address;
    out->size = (uint8_t)insn->size;
    out->valid = 1;
    memcpy(out->bytes, insn->bytes, insn->size < sizeof(out->bytes) ? insn->size : sizeof(out->bytes));
    strncpy(out->mnemonic, insn->mnemonic, sizeof(out->mnemonic) - 1);
    strncpy(out->operands, insn->op_str, sizeof(out->operands) - 1);

    if (is_stop_mnemonic(insn->mnemonic)) {
        out->flow = ROSETTE_FLOW_STOP;
    } else if (insn->detail != NULL && cs_insn_group(decoder->handle, insn, CS_GRP_RET)) {
        out->flow = ROSETTE_FLOW_RETURN;
    } else if (insn->detail != NULL && cs_insn_group(decoder->handle, insn, CS_GRP_CALL)) {
        out->flow = ROSETTE_FLOW_CALL;
    } else if (insn->detail != NULL && cs_insn_group(decoder->handle, insn, CS_GRP_JUMP)) {
        out->flow = is_unconditional_jump(insn->mnemonic)
            ? ROSETTE_FLOW_UNCONDITIONAL_JUMP
            : ROSETTE_FLOW_CONDITIONAL_JUMP;
    }

    if ((out->flow == ROSETTE_FLOW_CALL || out->flow == ROSETTE_FLOW_CONDITIONAL_JUMP ||
         out->flow == ROSETTE_FLOW_UNCONDITIONAL_JUMP) && insn->detail != NULL &&
        insn->detail->x86.op_count > 0 && insn->detail->x86.operands[0].type == X86_OP_IMM) {
        const int64_t target = insn->detail->x86.operands[0].imm;
        if (target >= 0 && (uint64_t)target <= UINT32_MAX) {
            out->direct = 1;
            out->direct_target = (uint32_t)target;
        }
    }
    return 1;
}
