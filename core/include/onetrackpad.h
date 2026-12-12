// C interface to the Rust transport in core/. See core/src/ffi.rs.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define OT_MAX_DATAGRAM 1200

typedef struct OtEndpoint OtEndpoint;

// Which fields matter depends on `kind`, see core/src/input.rs:
// 1 enter, 2 release, 3 leave, 4 button, 5 scroll, 6 key, 7 modifiers, 8 status
typedef struct {
    uint8_t kind, edge, number, phase, momentum;
    bool down, repeat, continuous, ready;
    uint16_t code, version;
    uint32_t session;
    int32_t line_x, line_y;
    double fixed_x, fixed_y, point_x, point_y, fraction;
    uint64_t flags;
} OtInput;

typedef struct {
    uint8_t kind;   // 1 connected, 2 motion, 3 input, 4 closed
    uint8_t reason; // closed: 1 could not connect, 2 timed out, 3 by the other side
    double dx, dy;
    OtInput input;
} OtEvent;

OtEndpoint *ot_connect(const uint8_t *secret, size_t len, uint64_t now_us);
OtEndpoint *ot_listen(const uint8_t *secret, size_t len);
void ot_free(OtEndpoint *e);
bool ot_handle(OtEndpoint *e, uint64_t now_us, const uint8_t *data, size_t len);
size_t ot_poll_transmit(OtEndpoint *e, uint64_t now_us, uint8_t *out);
uint64_t ot_next_timeout(const OtEndpoint *e);
void ot_motion(OtEndpoint *e, double dx, double dy);
bool ot_send(OtEndpoint *e, const OtInput *input);
uint64_t ot_silence(const OtEndpoint *e, uint64_t now_us);
uint64_t ot_round_trip(const OtEndpoint *e);
void ot_close(OtEndpoint *e);
bool ot_poll_event(OtEndpoint *e, OtEvent *out);
