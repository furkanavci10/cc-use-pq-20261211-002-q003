`include "ledger_codes.vh"

// Metering basis for one berth.
//
// A session begins on its original instrument (leg 0).  A single replacement
// instrument (leg 1) may be registered in the same session.  Each leg owns
// its own counter and sequence anchor, so a wrap or a sequence number that
// happens to repeat on the other instrument can never be read as a delta
// across the two counting bases.
//
// The two endpoints of the exchange come from the service sheet and may be
// submitted in either order:
//   * a replacement-meter endpoint records the new start reading;
//   * an original-meter endpoint records the old final reading and credits the
//     remaining old-leg usage from the last accepted old anchor to it.
//
// Completing an exchange requires both endpoints.  A missing endpoint or a
// rejected conflicting endpoint leaves an explicit gap; the difference
// between the two counter values is never booked as usage.
module meter_capture (
    input wire clk,
    input wire rst,
    input wire [1:0] bay,
    input wire new_session,
    input wire [15:0] session_meter,
    input wire [15:0] session_id,
    input wire closed,
    input wire observe,
    input wire resync,
    input wire swap,
    input wire swap_start_role,
    input wire [15:0] raw_meter,
    input wire [23:0] raw_count,
    input wire [7:0] raw_sequence,
    input wire [23:0] max_step,
    output reg [4:0] sample_status,
    output reg [4:0] resync_status,
    output reg [4:0] swap_status,
    output reg [23:0] sample_units,
    output reg [7:0] sample_gap,
    output reg sample_wrap,
    output reg [23:0] swap_units,
    output reg [7:0] swap_gap,
    output reg swap_wrap,
    output reg swap_credit,
    output reg route_ok,
    output reg [23:0] last_count,
    output reg [7:0] last_sequence,
    output reg seeded,
    output reg held,
    output reg [15:0] meter_id,
    output reg exchange_complete,
    output reg exchange_pending,
    output reg exchange_used,
    output reg exchange_conflict,
    output reg swap_next_complete,
    output reg swap_next_pending,
    output reg swap_next_conflict,
    output reg [15:0] good_samples,
    output reg [15:0] missing_samples,
    output reg [15:0] wrap_count,
    output reg [15:0] disruptions,
    output reg [15:0] recoveries,
    output reg [4:0] last_fault,
    output reg [159:0] leg0_view,
    output reg [159:0] leg1_view,
    output reg [159:0] exchange_view
);
    // The third index bit selects the leg; the low two bits select the bay.
    reg [23:0] counts [0:7];
    reg [7:0] sequences [0:7];
    reg [23:0] first_counts [0:7];
    reg [7:0] first_sequences [0:7];
    reg [31:0] leg_units [0:7];
    reg [15:0] leg_meters [0:7];
    reg [7:0] have_anchor;
    reg [7:0] hold_state;

    reg [3:0] swap_started_r;
    reg [3:0] final_recorded;
    reg [3:0] final_valid;
    reg [3:0] swap_conflict_r;
    reg [15:0] session_latched [0:3];
    reg [15:0] good [0:3];
    reg [15:0] missing [0:3];
    reg [15:0] wraps [0:3];
    reg [15:0] blocked [0:3];
    reg [15:0] restored [0:3];
    reg [4:0] faults [0:3];

    reg [2:0] idx0;
    reg [2:0] idx1;
    reg [2:0] idx_active;
    reg [2:0] idx_route;
    reg new_leg;
    reg old_leg;
    reg swap_is_start;
    reg complete_c;
    reg final_valid_c;
    reg [4:0] status0;
    reg [23:0] units0;
    reg [7:0] gap0;
    reg wrap0;
    reg [7:0] seq_delta0;
    reg [23:0] count_delta0;
    reg [7:0] active_seq_delta;
    reg [7:0] final_seq_delta;
    reg [23:0] final_count_delta;
    integer i;

    function [15:0] add_sat16;
        input [15:0] previous;
        input [7:0] extra;
        reg [16:0] extended_value;
        begin
            extended_value = {1'b0, previous} + {9'b0, extra};
            add_sat16 = extended_value[16] ? 16'hffff : extended_value[15:0];
        end
    endfunction

    function [31:0] add_sat32;
        input [31:0] previous;
        input [23:0] extra;
        reg [32:0] extended_value;
        begin
            extended_value = {1'b0, previous} + {9'b0, extra};
            add_sat32 = extended_value[32] ? 32'hffffffff : extended_value[31:0];
        end
    endfunction

    always @* begin
        idx0 = {1'b0, bay};
        idx1 = {1'b1, bay};
        idx_active = swap_started_r[bay] ? idx1 : idx0;

        // Frame routing.  Before the exchange every accepted frame belongs to
        // the original instrument.  Afterwards the two identifiers address
        // their own leg; anything else is foreign to this session.
        new_leg = 1'b0;
        old_leg = 1'b0;
        route_ok = 1'b0;
        if (!swap_started_r[bay]) begin
            old_leg = raw_meter == leg_meters[idx0];
            route_ok = old_leg;
        end else if (raw_meter == leg_meters[idx1]) begin
            new_leg = 1'b1;
            route_ok = 1'b1;
        end else if (raw_meter == leg_meters[idx0]) begin
            old_leg = 1'b1;
            route_ok = 1'b1;
        end
        idx_route = new_leg ? idx1 : idx0;

        // Only the instrument that owns the incoming frame is evaluated.  The
        // other leg's anchor is untouched, so its own wrap or repeated
        // sequence cannot leak into this delta.
        seq_delta0 = raw_sequence - sequences[idx_route];
        count_delta0 = raw_count - counts[idx_route];
        units0 = 0;
        gap0 = 0;
        wrap0 = 1'b0;
        if (hold_state[idx_route]) begin
            status0 = `ST_HELD;
        end else if (!have_anchor[idx_route]) begin
            status0 = `ST_OK;
        end else if (seq_delta0 == 0) begin
            status0 = count_delta0 == 0 ? `ST_RETRY : `ST_CONFLICT;
        end else if (seq_delta0[7]) begin
            status0 = `ST_STALE;
        end else if (count_delta0 > max_step) begin
            status0 = `ST_JUMP;
        end else begin
            status0 = `ST_OK;
            units0 = count_delta0;
            gap0 = seq_delta0 - 1'b1;
            wrap0 = raw_count < counts[idx_route];
        end

        if (!route_ok) begin
            sample_status = `ST_ID;
        end else if (old_leg && final_recorded[bay]) begin
            // An accepted final reading closes the old leg.  Repeated old
            // frames, including ones whose sequence equals a new-meter frame,
            // must not move any anchor.  A merely rejected endpoint does not
            // close the leg, so legitimate old usage can still be billed
            // while the exchange remains disputed.
            sample_status = `ST_STALE;
        end else begin
            sample_status = status0;
        end
        sample_units = sample_status == `ST_OK ? units0 : 24'b0;
        sample_gap = sample_status == `ST_OK ? gap0 : 8'b0;
        sample_wrap = sample_status == `ST_OK && wrap0;

        // Recovery only re-anchors the instrument that currently owns the
        // session.  A final old reading is an exchange endpoint, not a
        // resynchronisation of the new basis.
        active_seq_delta = raw_sequence - sequences[idx_active];
        if (raw_meter != leg_meters[idx_active]) begin
            resync_status = `ST_ID;
        end else if (!hold_state[idx_active]) begin
            resync_status = `ST_PHASE;
        end else if (active_seq_delta == 0 || active_seq_delta[7]) begin
            resync_status = `ST_STALE;
        end else begin
            resync_status = `ST_OK;
        end

        // Exchange endpoints.  The start-reading endpoint names the
        // replacement instrument; the final-reading endpoint names the
        // original instrument.  The role is carried explicitly so the same
        // two readings produce the same result in either arrival order.
        swap_is_start = swap && swap_start_role;
        swap_status = `ST_OK;
        swap_units = 0;
        swap_gap = 0;
        swap_wrap = 1'b0;
        final_valid_c = 1'b0;
        final_seq_delta = 0;
        final_count_delta = 0;

        if (swap && swap_is_start) begin
            if (swap_started_r[bay]) begin
                if (raw_meter == leg_meters[idx1] &&
                    raw_sequence == first_sequences[idx1] &&
                    raw_count == first_counts[idx1]) begin
                    swap_status = `ST_RETRY;
                end else begin
                    swap_status = `ST_PHASE;
                end
            end else if (raw_meter == leg_meters[idx0]) begin
                // The original instrument cannot be the replacement basis.
                swap_status = `ST_CONFLICT;
            end
        end else if (swap) begin
            if (raw_meter != leg_meters[idx0]) begin
                // A final reading always belongs to the original instrument.
                swap_status = `ST_ID;
            end else if (final_recorded[bay]) begin
                if (raw_sequence == sequences[idx0] &&
                    raw_count == counts[idx0]) begin
                    swap_status = `ST_RETRY;
                end else begin
                    swap_status = `ST_PHASE;
                end
            end else if (!have_anchor[idx0]) begin
                // Evidence of where old coverage ends, but no old coverage
                // start: the endpoint is recorded, yet the old interval can
                // never be confirmed.  The exchange therefore stays
                // explicitly incomplete rather than treating the counter
                // basis change as usage.
                swap_status = `ST_OK;
            end else begin
                final_seq_delta = raw_sequence - sequences[idx0];
                final_count_delta = raw_count - counts[idx0];
                if (final_seq_delta == 0 && final_count_delta == 0) begin
                    swap_status = `ST_OK;
                    final_valid_c = 1'b1;
                end else if (final_seq_delta == 0) begin
                    swap_status = `ST_CONFLICT;
                end else if (final_seq_delta[7]) begin
                    swap_status = `ST_STALE;
                end else if (final_count_delta > max_step) begin
                    swap_status = `ST_JUMP;
                end else begin
                    swap_status = `ST_OK;
                    final_valid_c = 1'b1;
                    swap_units = final_count_delta;
                    swap_gap = final_seq_delta - 1'b1;
                    swap_wrap = raw_count < counts[idx0];
                end
            end
        end
        swap_credit = swap && !swap_is_start && final_valid_c;

        complete_c = swap_started_r[bay] && final_recorded[bay] &&
                     final_valid[bay] && !swap_conflict_r[bay];

        last_count = counts[idx_active];
        last_sequence = sequences[idx_active];
        seeded = have_anchor[idx_active];
        held = hold_state[idx_active];
        meter_id = leg_meters[idx_active];
        exchange_complete = complete_c;
        exchange_used = swap_started_r[bay] || final_recorded[bay] ||
                        swap_conflict_r[bay];
        exchange_pending = exchange_used && !complete_c;
        exchange_conflict = swap_conflict_r[bay];

        good_samples = good[bay];
        missing_samples = missing[bay];
        wrap_count = wraps[bay];
        disruptions = blocked[bay];
        recoveries = restored[bay];
        last_fault = faults[bay];

        // Exchange state as it will stand once this request commits.  The
        // response is computed combinationally from the same request, so it
        // must describe the post-edge state rather than the state before it.
        // Each expression mirrors the sequential block exactly.
        swap_next_complete = complete_c;
        swap_next_conflict = swap_conflict_r[bay];
        if (swap) begin
            if (swap_is_start) begin
                if (swap_status == `ST_OK) begin
                    // Start commits; a prior conflict is not cleared here.
                    swap_next_complete = final_recorded[bay] && final_valid[bay] &&
                                         !swap_conflict_r[bay];
                end else if (swap_status == `ST_CONFLICT ||
                             swap_status == `ST_PHASE) begin
                    swap_next_conflict = 1'b1;
                end
            end else if (swap_status == `ST_OK) begin
                if (have_anchor[idx0]) begin
                    // A valid final closes the old leg and clears any prior
                    // endpoint conflict, so the exchange is complete exactly
                    // when a start reading was already registered.
                    swap_next_complete = swap_started_r[bay];
                    swap_next_conflict = 1'b0;
                end else begin
                    swap_next_complete = 1'b0;
                end
            end else if (swap_status == `ST_CONFLICT ||
                         swap_status == `ST_JUMP ||
                         swap_status == `ST_STALE) begin
                swap_next_conflict = 1'b1;
            end
        end
        swap_next_pending = ((swap && swap_status == `ST_OK) ||
                             (swap_started_r[bay] && !final_recorded[bay]) ||
                             swap_next_conflict) && !swap_next_complete;
        // Retained evidence, one page per instrument plus one exchange page.
        // Counters and intervals stay readable after checkout so a voucher's
        // confirmed energy can be reconciled to instrument and interval.
        leg0_view = 0;
        leg0_view[15:0] = leg_meters[idx0];
        leg0_view[39:16] = first_counts[idx0];
        leg0_view[47:40] = first_sequences[idx0];
        leg0_view[71:48] = counts[idx0];
        leg0_view[79:72] = sequences[idx0];
        leg0_view[111:80] = leg_units[idx0];
        leg0_view[112] = have_anchor[idx0];
        leg0_view[113] = hold_state[idx0];
        leg0_view[114] = final_recorded[bay];
        leg0_view[115] = final_valid[bay];
        leg0_view[116] = swap_conflict_r[bay];
        leg0_view[117] = leg_meters[idx0] != 0;
        leg0_view[118] = !swap_started_r[bay];
        leg0_view[119] = 1'b0;
        leg0_view[143:120] = counts[idx0];
        leg0_view[151:144] = sequences[idx0];

        leg1_view = 0;
        leg1_view[15:0] = leg_meters[idx1];
        leg1_view[39:16] = first_counts[idx1];
        leg1_view[47:40] = first_sequences[idx1];
        leg1_view[71:48] = counts[idx1];
        leg1_view[79:72] = sequences[idx1];
        leg1_view[111:80] = leg_units[idx1];
        leg1_view[112] = have_anchor[idx1];
        leg1_view[113] = hold_state[idx1];
        leg1_view[117] = swap_started_r[bay];
        leg1_view[118] = swap_started_r[bay];
        leg1_view[151:144] = 0;

        exchange_view = 0;
        exchange_view[15:0] = session_latched[bay];
        exchange_view[16] = swap_started_r[bay] || final_recorded[bay] ||
                            swap_conflict_r[bay];
        exchange_view[17] = swap_started_r[bay];
        exchange_view[18] = final_recorded[bay];
        exchange_view[19] = complete_c;
        exchange_view[20] = swap_conflict_r[bay];
        exchange_view[21] = (swap_started_r[bay] || final_recorded[bay] ||
                             swap_conflict_r[bay]) && !complete_c;
        exchange_view[22] = have_anchor[idx0];
        exchange_view[23] = have_anchor[idx1];
        exchange_view[39:24] = leg_meters[idx0];
        exchange_view[55:40] = leg_meters[idx1];
        exchange_view[87:64] = leg_units[idx0];
        exchange_view[119:96] = leg_units[idx1];
        exchange_view[127:120] = sequences[idx0];
        exchange_view[151:128] = counts[idx0];
        exchange_view[159:152] = {6'b0, swap_conflict_r[bay], 1'b0};
    end

    always @(posedge clk) begin
        if (rst) begin
            have_anchor <= 0;
            hold_state <= 0;
            swap_started_r <= 0;
            final_recorded <= 0;
            final_valid <= 0;
            swap_conflict_r <= 0;
            for (i = 0; i < 8; i = i + 1) begin
                counts[i] <= 0;
                sequences[i] <= 0;
                first_counts[i] <= 0;
                first_sequences[i] <= 0;
                leg_units[i] <= 0;
                leg_meters[i] <= 0;
            end
            for (i = 0; i < 4; i = i + 1) begin
                session_latched[i] <= 0;
                good[i] <= 0;
                missing[i] <= 0;
                wraps[i] <= 0;
                blocked[i] <= 0;
                restored[i] <= 0;
                faults[i] <= 0;
            end
        end else if (new_session) begin
            have_anchor[idx0] <= 1'b0;
            have_anchor[idx1] <= 1'b0;
            hold_state[idx0] <= 1'b0;
            hold_state[idx1] <= 1'b0;
            swap_started_r[bay] <= 1'b0;
            final_recorded[bay] <= 1'b0;
            final_valid[bay] <= 1'b0;
            swap_conflict_r[bay] <= 1'b0;
            counts[idx0] <= 0;
            sequences[idx0] <= 0;
            first_counts[idx0] <= 0;
            first_sequences[idx0] <= 0;
            leg_units[idx0] <= 0;
            counts[idx1] <= 0;
            sequences[idx1] <= 0;
            first_counts[idx1] <= 0;
            first_sequences[idx1] <= 0;
            leg_units[idx1] <= 0;
            leg_meters[idx0] <= session_meter;
            leg_meters[idx1] <= 0;
            session_latched[bay] <= session_id;
            good[bay] <= 0;
            missing[bay] <= 0;
            wraps[bay] <= 0;
            blocked[bay] <= 0;
            restored[bay] <= 0;
            faults[bay] <= 0;
        end else if (closed) begin
            // Evidence is deliberately retained for post-checkout
            // reconciliation; only live anchoring is retired.
            have_anchor[idx0] <= 1'b0;
            have_anchor[idx1] <= 1'b0;
            hold_state[idx0] <= 1'b0;
            hold_state[idx1] <= 1'b0;
        end else begin
            if (swap) begin
                if (swap_is_start) begin
                    if (swap_status == `ST_OK) begin
                        leg_meters[idx1] <= raw_meter;
                        counts[idx1] <= raw_count;
                        sequences[idx1] <= raw_sequence;
                        first_counts[idx1] <= raw_count;
                        first_sequences[idx1] <= raw_sequence;
                        leg_units[idx1] <= 0;
                        have_anchor[idx1] <= 1'b1;
                        hold_state[idx1] <= 1'b0;
                        swap_started_r[bay] <= 1'b1;
                    end else if (swap_status == `ST_CONFLICT ||
                                 swap_status == `ST_PHASE) begin
                        // A rejected start reading is disputed evidence; the
                        // exchange stays open with an explicit gap.
                        if (!swap_conflict_r[bay]) begin
                            blocked[bay] <= add_sat16(blocked[bay], 8'd1);
                        end
                        swap_conflict_r[bay] <= 1'b1;
                        faults[bay] <= swap_status;
                    end
                end else if (swap_status == `ST_OK) begin
                    final_recorded[bay] <= 1'b1;
                    if (have_anchor[idx0]) begin
                        final_valid[bay] <= 1'b1;
                        counts[idx0] <= raw_count;
                        sequences[idx0] <= raw_sequence;
                        leg_units[idx0] <= add_sat32(leg_units[idx0], swap_units);
                        hold_state[idx0] <= 1'b0;
                        missing[bay] <= add_sat16(missing[bay], swap_gap);
                        if (swap_wrap) begin
                            wraps[bay] <= add_sat16(wraps[bay], 8'd1);
                        end
                        swap_conflict_r[bay] <= 1'b0;
                    end else begin
                        // Coverage end without a coverage start cannot
                        // confirm old energy.
                        final_valid[bay] <= 1'b0;
                    end
                end else if (swap_status == `ST_CONFLICT ||
                             swap_status == `ST_JUMP ||
                             swap_status == `ST_STALE) begin
                    // Rejected evidence never becomes usage and is not
                    // recorded as a final reading, leaving the gap explicit.
                    if (!swap_conflict_r[bay]) begin
                        blocked[bay] <= add_sat16(blocked[bay], 8'd1);
                    end
                    swap_conflict_r[bay] <= 1'b1;
                    hold_state[idx0] <= 1'b0;
                    faults[bay] <= swap_status;
                end
            end

            if (observe && route_ok) begin
                case (sample_status)
                    `ST_OK: begin
                        counts[idx_route] <= raw_count;
                        sequences[idx_route] <= raw_sequence;
                        if (!have_anchor[idx_route]) begin
                            have_anchor[idx_route] <= 1'b1;
                            first_counts[idx_route] <= raw_count;
                            first_sequences[idx_route] <= raw_sequence;
                            leg_units[idx_route] <= 0;
                        end else begin
                            leg_units[idx_route] <=
                                add_sat32(leg_units[idx_route], sample_units);
                        end
                        good[bay] <= add_sat16(good[bay], 8'd1);
                        missing[bay] <= add_sat16(missing[bay], sample_gap);
                        if (sample_wrap) begin
                            wraps[bay] <= add_sat16(wraps[bay], 8'd1);
                        end
                    end
                    `ST_CONFLICT, `ST_JUMP: begin
                        hold_state[idx_route] <= 1'b1;
                        blocked[bay] <= add_sat16(blocked[bay], 8'd1);
                        faults[bay] <= sample_status;
                    end
                    default: begin
                        // Old, repeated and foreign observations leave every
                        // anchor intact.
                    end
                endcase
            end

            if (resync && resync_status == `ST_OK) begin
                have_anchor[idx_active] <= 1'b1;
                hold_state[idx_active] <= 1'b0;
                counts[idx_active] <= raw_count;
                sequences[idx_active] <= raw_sequence;
                restored[bay] <= add_sat16(restored[bay], 8'd1);
            end
        end
    end
endmodule
