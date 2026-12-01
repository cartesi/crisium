// The test fixture's application. It runs from RAM without an operating system and follows the rollups
// protocol through HTIF yields and the cmio buffers. An input whose payload has a lowercase letter is
// rejected. Any other input is accepted and emits the same notice. At every acceptance the tx buffer holds
// the outputs Merkle root, taken from a table app-data.lua computes, so the application does no hashing.
// An epoch with more notices than the table covers ends with an exception.

#include <stddef.h>
#include <stdint.h>

#include <cartesi-machine/cm.h>

#include "app-data.h"

#define HASH_SIZE 32
#define HASH_WORD_COUNT 4
#define ABI_WORD_SIZE 32
#define SELECTOR_SIZE 4
// The payload is the last of the eight arguments of
// EvmAdvance(uint256,address,address,uint256,uint256,uint256,uint256,bytes)
#define EVM_ADVANCE_PAYLOAD_ARGUMENT 7

static volatile uint64_t *const htif_tohost = (volatile uint64_t *) (uintptr_t) CM_AR_HTIF_START;
static volatile uint64_t *const htif_fromhost = (volatile uint64_t *) (uintptr_t) (CM_AR_HTIF_START + 8);
static const uint8_t *const rx_buffer = (const uint8_t *) (uintptr_t) CM_AR_CMIO_RX_BUFFER_START;
static uint64_t *const tx_buffer = (uint64_t *) (uintptr_t) CM_AR_CMIO_TX_BUFFER_START;

static void copy_words(uint64_t *destination, const uint64_t *source, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        destination[i] = source[i];
    }
}

// The host reads and writes the cmio buffers during the yield, so the barriers keep every access to them
// on its side of the yield.
static void yield(uint64_t command, uint64_t reason, uint64_t data) {
    __asm__ volatile("" ::: "memory");
    *htif_fromhost = 0;
    *htif_tohost = ((uint64_t) CM_HTIF_DEV_YIELD << CM_HTIF_DEV_SHIFT) | (command << CM_HTIF_CMD_SHIFT) |
        (reason << CM_HTIF_REASON_SHIFT) | (data & CM_HTIF_DATA_MASK);
    __asm__ volatile("" ::: "memory");
}

// ABI words are big-endian. The values read here fit in their last 8 bytes.
static uint64_t read_abi_word(const uint8_t *word) {
    uint64_t value = 0;
    for (int i = ABI_WORD_SIZE - 8; i < ABI_WORD_SIZE; ++i) {
        value = (value << 8) | word[i];
    }
    return value;
}

static int has_lowercase_letter(const uint8_t *data, uint64_t length) {
    for (uint64_t i = 0; i < length; ++i) {
        if (data[i] >= 'a' && data[i] <= 'z') {
            return 1;
        }
    }
    return 0;
}

int main(void) {
    uint64_t notice_count = 0;
    copy_words(tx_buffer, outputs_roots[notice_count], HASH_WORD_COUNT);
    yield(CM_HTIF_YIELD_CMD_MANUAL, CM_HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED, HASH_SIZE);
    for (;;) {
        const uint8_t *arguments = rx_buffer + SELECTOR_SIZE;
        const uint8_t *payload_word = arguments + read_abi_word(arguments + EVM_ADVANCE_PAYLOAD_ARGUMENT * ABI_WORD_SIZE);
        if (has_lowercase_letter(payload_word + ABI_WORD_SIZE, read_abi_word(payload_word))) {
            yield(CM_HTIF_YIELD_CMD_MANUAL, CM_HTIF_YIELD_MANUAL_REASON_RX_REJECTED, 0);
            continue;
        }
        if (notice_count == MAX_NOTICE_COUNT) {
            yield(CM_HTIF_YIELD_CMD_MANUAL, CM_HTIF_YIELD_MANUAL_REASON_TX_EXCEPTION, 0);
        }
        copy_words(tx_buffer, notice, NOTICE_WORD_COUNT);
        yield(CM_HTIF_YIELD_CMD_AUTOMATIC, CM_HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT, NOTICE_LENGTH);
        ++notice_count;
        copy_words(tx_buffer, outputs_roots[notice_count], HASH_WORD_COUNT);
        yield(CM_HTIF_YIELD_CMD_MANUAL, CM_HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED, HASH_SIZE);
    }
}
