`timescale 1ns/1ps
`include "ledger_codes.vh"
module exchange_tb;
    `include "harness.svh"

    reg [159:0] saved_invoice;
    reg [1023:0] wave_path;

    // A voucher's confirmed energy must reconcile to the instrument and the
    // interval that produced it.  Pages 1/2 name each leg's start and end
    // counters and its confirmed energy; page 3 names both instruments and
    // the exchange endpoints.
    task check_leg;
        input [159:0] view;
        input [15:0] meter;
        input [23:0] first_count;
        input [7:0] first_seq;
        input [23:0] last_count;
        input [7:0] last_seq;
        input [31:0] units;
        begin
            expect_eq(view[15:0], meter, "leg instrument");
            expect_eq(view[39:16], first_count, "leg interval start counter");
            expect_eq(view[47:40], first_seq, "leg interval start sequence");
            expect_eq(view[71:48], last_count, "leg interval end counter");
            expect_eq(view[79:72], last_seq, "leg interval end sequence");
            expect_eq(view[111:80], units, "leg confirmed energy");
        end
    endtask

    // Full two-ended exchange: the old final reading is present, so every
    // voucher energy must reconcile to both instruments and intervals.
    task exchange_complete;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            expect_eq(result[23:0], 250, "old leg usage before the exchange");
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            expect_eq(result[47:0], {16'd200, 8'd4, 24'd3000}, "new start echoed");
            expect_eq(result[49], 0, "start endpoint confirms no old usage");
            expect_eq(result[85], 0, "exchange complete after start only");
            expect_eq(result[83], 1, "start endpoint leaves the exchange open");
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            expect_eq(result[23:0], 200, "new leg bills from its own anchor");
            expect_eq(result[34], 0, "new leg was not treated as a fresh seed");
            // Old final reading arrives after new-leg usage.  Its delta is
            // measured from the old anchor, never from the new counter.
            exchange(0, 9, 0, 100, 3, 1_500, `ST_OK);
            expect_eq(result[73:50], 250, "old final credits remaining old interval");
            expect_eq(result[49], 1, "final endpoint is a credit");
            expect_eq(result[84], 1, "both endpoints complete the exchange");
            expect_eq(result[83], 0, "no pending gap once both ends arrived");
            sample(0, 9, 200, 6, 3_260, `ST_OK);
            expect_eq(result[23:0], 60, "new leg continues independently");
            // A late frame carrying the old identity and a sequence number
            // that also exists on the new instrument must not move anything.
            sample(0, 9, 100, 6, 9_999, `ST_STALE);
            transact(`OP_METER, 0, 0, 1, `ST_OK);
            check_leg(result, 100, 1_000, 0, 1_500, 3, 500);
            expect_eq(result[114], 1, "old leg records its final reading");
            expect_eq(result[115], 1, "old final reading is valid");
            transact(`OP_METER, 0, 0, 2, `ST_OK);
            check_leg(result, 200, 3_000, 4, 3_260, 6, 260);
            expect_eq(result[117], 1, "replacement leg present");
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[21], 0, "exchange complete has no gap");
            expect_eq(result[18], 1, "old final endpoint on file");
            expect_eq(result[17], 1, "new start endpoint on file");
            expect_eq(result[87:64], 500, "old leg energy retained");
            expect_eq(result[119:96], 260, "new leg energy retained");
            expect_eq(result[22], 1, "old anchor still evidence-visible");
            expect_eq(result[23], 1, "new anchor evidence-visible");

            // Session rate and reminder bound are unchanged by the exchange.
            transact(`OP_SESSION, 0, 0, 0, `ST_OK);
            expect_eq(result[31:16], 200, "session follows the replacement instrument");
            expect_eq(result[65:58], 1, "booked tariff revision unchanged");
            expect_eq(result[81:66], 3, "booked unit price unchanged");
            expect_eq(result[55:32], 24'h100000, "reminder bound unchanged");

            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 760, 2_280, 0);
            expect_eq(invoice_data, result, "published voucher mirrors the response");
            saved_invoice = result;
            transact(`OP_CHARGE, 0, 0, 0, `ST_OK);
            expect_eq(result[31:0], 760, "two legs reconcile to one confirmed total");
            // Evidence survives checkout for reconciliation.
            transact(`OP_METER, 0, 0, 1, `ST_OK);
            check_leg(result, 100, 1_000, 0, 1_500, 3, 500);
            transact(`OP_METER, 0, 0, 2, `ST_OK);
            check_leg(result, 200, 3_000, 4, 3_260, 6, 260);
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[19], 1, "post-checkout exchange still complete");
            expect_eq(result[15:0], 9, "evidence names the session");
            expect_eq(result[39:24], 100, "evidence names the original instrument");
            expect_eq(result[55:40], 200, "evidence names the replacement instrument");
            $display("Exchange complete: old 500 + new 260 = 760 across two instruments");
        end
    endtask

    // Same two endpoint readings, submitted in the opposite order, must give
    // the same confirmed usage and the same voucher.
    task exchange_reverse;
        reg [159:0] forward_invoice;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 0, 100, 3, 1_500, `ST_OK);
            expect_eq(result[73:50], 250, "final-first still credits old interval");
            expect_eq(result[83], 1, "final first leaves the exchange open");
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            expect_eq(result[84], 1, "start second completes the exchange");
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            sample(0, 9, 200, 6, 3_260, `ST_OK);
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 760, 2_280, 0);
            forward_invoice = result;

            // Replay the same readings with the start reading first.
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            exchange(0, 9, 0, 100, 3, 1_500, `ST_OK);
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            sample(0, 9, 200, 6, 3_260, `ST_OK);
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            expect_eq(result, forward_invoice, "arrival order cannot change the voucher");
            $display("Exchange reversed: identical 760 confirmed either arrival order");
        end
    endtask

    // Only the replacement start arrives: new-meter usage is known, while the
    // range from the last old anchor to the exchange boundary stays open.
    task exchange_missing_final;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            sample(0, 9, 200, 6, 3_260, `ST_OK);
            transact(`OP_SESSION, 0, 0, 0, `ST_OK);
            expect_eq(result[83], 1, "missing final keeps the session incomplete");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 510, 1_530, 3'b010);
            expect_eq(result[99:68], 510, "known old and new usage stays confirmed");
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[17], 1, "new start endpoint on file");
            expect_eq(result[18], 0, "old final endpoint absent");
            expect_eq(result[19], 0, "exchange not complete");
            expect_eq(result[21], 1, "gap is explicit");
            expect_eq(result[87:64], 250, "old known energy still retained");
            expect_eq(result[119:96], 260, "new known energy retained");
            $display("Exchange missing final: 510 confirmed, old boundary gap kept explicit");
        end
    endtask

    // Conflicting evidence and the absence of a switch point must never turn
    // a counter-basis change into usage.
    task exchange_conflict;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            // A final reading whose sequence equals the accepted old anchor
            // but whose counter disagrees is a contradiction, not a delta.
            exchange(0, 9, 0, 100, 1, 8_000, `ST_CONFLICT);
            expect_eq(result[73:50], 0, "conflicting endpoint books nothing");
            transact(`OP_METER, 0, 0, 0, `ST_OK);
            expect_eq(result[23:0], 1250, "conflict leaves the old anchor intact");
            expect_eq(result[38:34], `ST_CONFLICT, "conflict reason retained");
            // A start reading from the original identity cannot open a new
            // basis.
            exchange(0, 9, 1, 100, 2, 1_300, `ST_CONFLICT);
            expect_eq(result[73:50], 0, "same-identity start books nothing");
            // Register a genuine replacement, then submit contradictory old
            // evidence: the gap may not collapse into energy.
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            exchange(0, 9, 0, 100, 1, 7_777, `ST_CONFLICT);
            expect_eq(result[73:50], 0, "conflicting final books nothing");
            expect_eq(result[85], 1, "conflict state visible on the response");
            sample(0, 9, 200, 5, 3_100, `ST_OK);
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[17], 1, "start endpoint retained");
            expect_eq(result[18], 0, "rejected final not recorded");
            expect_eq(result[19], 0, "exchange stays incomplete");
            expect_eq(result[20], 1, "conflict latched");
            expect_eq(result[21], 1, "gap explicit");
            expect_eq(result[87:64], 250, "old confirmed energy untouched");
            expect_eq(result[119:96], 100, "new leg energy only");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 350, 1_050, 3'b010);
            expect_eq(result[99:68], 350, "counter change not booked as energy");
            $display("Exchange conflict: nothing invented, 250 + 100 = 350 confirmed, gap explicit");
        end
    endtask

    // A missing switch point altogether: no start reading, old final only.
    task exchange_no_start;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 0, 100, 2, 1_400, `ST_OK);
            expect_eq(result[73:50], 150, "final still credits the old interval");
            // No replacement was ever established, so the second instrument's
            // frames are foreign and cannot advance anything.
            sample(0, 9, 200, 7, 5_000, `ST_ID);
            transact(`OP_SESSION, 0, 0, 0, `ST_OK);
            expect_eq(result[31:16], 100, "session still leases the old instrument");
            expect_eq(result[83], 1, "missing switch point keeps session incomplete");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 400, 1_200, 3'b010);
            expect_eq(result[99:68], 400, "only the closed old interval is confirmed");
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[17], 0, "no start endpoint");
            expect_eq(result[18], 1, "final endpoint recorded");
            expect_eq(result[19], 0, "exchange incomplete");
            expect_eq(result[21], 1, "gap explicit");
            $display("Exchange without switch point: old interval only, 400 confirmed, gap explicit");
        end
    endtask

    // Late old final: after an interval on the new leg, the old final reading
    // is still attributed to the original meter and its own interval.
    task exchange_late_final;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_200, `ST_OK);
            exchange(0, 9, 1, 200, 252, 24'hffff_ff00, `ST_OK);
            // The replacement's own counter wraps; the delta stays small, so
            // it is a valid wrap on the new leg only.
            sample(0, 9, 200, 253, 24'h0000_0040, `ST_OK);
            expect_eq(result[23:0], 24'h140, "new leg wraps from its own anchor");
            expect_eq(result[32], 1, "wrap reported on the replacement leg");
            sample(0, 9, 200, 254, 24'h0000_0080, `ST_OK);
            expect_eq(result[23:0], 64, "new leg continues after wrap");
            // The new leg's sequence wraps forward through a number the old
            // leg also used; only the new leg's own anchor defines the delta.
            sample(0, 9, 200, 0, 24'h0000_00a0, `ST_OK);
            expect_eq(result[23:0], 32, "coincident sequence advances the new leg");
            exchange(0, 9, 0, 100, 2, 1_450, `ST_OK);
            expect_eq(result[73:50], 250, "late old final credits its own interval");
            expect_eq(result[84], 1, "late final completes the exchange");
            transact(`OP_METER, 0, 0, 1, `ST_OK);
            check_leg(result, 100, 1_000, 0, 1_450, 2, 450);
            transact(`OP_METER, 0, 0, 2, `ST_OK);
            check_leg(result, 200, 24'hffff_ff00, 252, 24'h0000_00a0, 0, 416);
            // A same-sequence old frame arriving after the final is stale and
            // must never push the new leg.
            sample(0, 9, 100, 0, 24'h0000_00f0, `ST_STALE);
            sample(0, 9, 200, 1, 24'h0000_00b4, `ST_OK);
            expect_eq(result[23:0], 20, "old same-sequence frame did not reach the new leg");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 886, 2_658, 0);
            expect_eq(result[99:68], 886, "both legs' confirmed energy");
            $display("Exchange late final: old 450 + new 436 = 886, old frames never advance the new leg");
        end
    endtask

    // Repeated endpoints are idempotent; a second, different endpoint for the
    // same role is a phase error and cannot rewrite history.
    task exchange_repeat;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_RETRY);
            exchange(0, 9, 1, 200, 5, 3_010, `ST_PHASE);
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            exchange(0, 9, 0, 100, 3, 1_500, `ST_OK);
            exchange(0, 9, 0, 100, 3, 1_500, `ST_RETRY);
            exchange(0, 9, 0, 100, 4, 1_600, `ST_PHASE);
            expect_eq(result[73:50], 0, "repeated or rejected endpoints add no energy");
            transact(`OP_METER, 0, 0, 1, `ST_OK);
            check_leg(result, 100, 1_000, 0, 1_500, 3, 500);
            sample(0, 9, 200, 6, 3_260, `ST_OK);
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 760, 2_280, 0);
            $display("Exchange repeat: duplicate endpoints idempotent, alternate endpoints rejected");
        end
    endtask

    // Malformed swap requests and foreign sessions must be rejected before
    // any metering state is touched.
    task exchange_format;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            transact(`OP_SWAP, 0, 9, {15'd1, 1'b1, 16'd200, 8'd4, 24'd3000},
                     `ST_FORMAT);
            transact(`OP_SWAP, 0, 0, swap_payload(1, 200, 4, 3000), `ST_FORMAT);
            transact(`OP_SWAP, 0, 9, swap_payload(1, 0, 4, 3000), `ST_FORMAT);
            transact(`OP_SWAP, 0, 8, swap_payload(1, 200, 4, 3000), `ST_ID);
            transact(`OP_SWAP, 0, 9, swap_payload(1, 200, 4, 3000), `ST_OK);
            // A final reading from an instrument that is neither leg is
            // rejected as a bad identity.
            exchange(0, 9, 0, 300, 5, 4_000, `ST_ID);
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[20], 0, "format and identity errors do not dispute");
            sample(0, 9, 200, 5, 3_100, `ST_OK);
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            // Only one old observation existed (the seed), so the old leg
            // contributes no confirmed energy; the new leg contributes 100.
            check_invoice(result, 0, 9, 1, 3, 100, 300, 3'b010);
            expect_eq(result[99:68], 100, "format errors never booked energy");
            $display("Exchange format: malformed and foreign endpoints rejected before any commit");
        end
    endtask

    // Cancellation is blocked while an exchange is unresolved, and an
    // exchange cannot be opened after the session has incurred energy through
    // its own legs in a way that could conceal a gap.
    task exchange_cancel_guard;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            transact(`OP_CANCEL, 0, 9, 0, `ST_CANCEL);
            transact(`OP_SESSION, 0, 0, 0, `ST_OK);
            expect_eq(result[82], 1, "unresolved exchange cannot be cancelled away");
            $display("Exchange cancel guard: open exchange keeps the session alive");
        end
    endtask

    // A completed exchange is no longer an unresolved dispute, so a session
    // with zero energy may still be cancelled.  A session that has already
    // billed through either leg remains non-cancellable as before.
    task exchange_cancel_after_complete;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            exchange(0, 9, 1, 200, 1, 2_000, `ST_OK);
            exchange(0, 9, 0, 100, 0, 1_000, `ST_OK);
            transact(`OP_CANCEL, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 0, 0, 3'b001);
            $display("Exchange cancel after complete: zero-energy session still cancellable");
        end
    endtask

    // A swap on one berth must not disturb another berth's independent
    // session, rate, or usage.
    task exchange_neighbor_isolation;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            add_rate(1, 0, 7);
            open_bay(0, 9, 0, 100, 24'h100000);
            open_bay(1, 4, 1, 500, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            sample(1, 4, 500, 0, 2_000, `ST_OK);
            sample(1, 4, 500, 1, 2_040, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            exchange(0, 9, 0, 100, 3, 1_500, `ST_OK);
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            sample(1, 4, 500, 2, 2_080, `ST_OK);
            expect_eq(result[23:0], 40, "neighbor keeps its own delta");
            transact(`OP_CHARGE, 1, 0, 0, `ST_OK);
            expect_eq(result[31:0], 80, "neighbor energy unaffected");
            expect_eq(result[79:32], 560, "neighbor price unaffected");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 700, 2_100, 0);
            transact(`OP_FINISH, 1, 4, 0, `ST_OK);
            check_invoice(result, 1, 4, 1, 7, 80, 560, 0);
            $display("Exchange neighbor: berth 0 exchanged, berth 1 untouched");
        end
    endtask

    // A final reading before any old observation has no coverage start, so
    // the old interval cannot be confirmed; the exchange stays incomplete
    // even when the replacement start is present.
    task exchange_final_no_old_anchor;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            exchange(0, 9, 0, 100, 0, 5_000, `ST_OK);
            expect_eq(result[73:50], 0, "no old anchor means no old credit");
            exchange(0, 9, 1, 200, 0, 9_000, `ST_OK);
            sample(0, 9, 200, 1, 9_100, `ST_OK);
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[17], 1, "new start endpoint on file");
            expect_eq(result[18], 1, "final endpoint on file");
            expect_eq(result[19], 0, "no old start means exchange incomplete");
            expect_eq(result[21], 1, "gap explicit");
            expect_eq(result[87:64], 0, "no old energy invented");
            expect_eq(result[119:96], 100, "new energy only");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 100, 300, 3'b010);
            $display("Exchange final before old anchor: no old credit, 100 new confirmed, gap explicit");
        end
    endtask

    // A later valid final reading resolves an earlier rejected endpoint: the
    // conflict is cleared, completion is reported in the same response, and
    // only the corrected interval is billed.
    task exchange_conflict_recovery;
        begin
            reset_bus();
            add_rate(0, 0, 3);
            open_bay(0, 9, 0, 100, 24'h100000);
            sample(0, 9, 100, 0, 1_000, `ST_OK);
            sample(0, 9, 100, 1, 1_250, `ST_OK);
            exchange(0, 9, 1, 200, 4, 3_000, `ST_OK);
            exchange(0, 9, 0, 100, 1, 7_777, `ST_CONFLICT);
            expect_eq(result[85], 1, "first final is disputed");
            expect_eq(result[84], 0, "disputed exchange incomplete");
            exchange(0, 9, 0, 100, 3, 1_500, `ST_OK);
            expect_eq(result[73:50], 250, "corrected final credits its interval");
            expect_eq(result[84], 1, "corrected final completes the exchange");
            expect_eq(result[83], 0, "no pending gap after resolution");
            expect_eq(result[85], 0, "conflict cleared on the response");
            sample(0, 9, 200, 5, 3_200, `ST_OK);
            transact(`OP_METER, 0, 0, 1, `ST_OK);
            check_leg(result, 100, 1_000, 0, 1_500, 3, 500);
            transact(`OP_METER, 0, 0, 3, `ST_OK);
            expect_eq(result[20], 0, "conflict no longer latched");
            expect_eq(result[19], 1, "exchange complete after recovery");
            transact(`OP_FINISH, 0, 9, 0, `ST_OK);
            check_invoice(result, 0, 9, 1, 3, 700, 2_100, 0);
            $display("Exchange conflict recovery: 500 + 200 = 700 after a valid final");
        end
    endtask

    initial begin
        if ($value$plusargs("vcd=%s", wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(1, exchange_tb);
        end
        exchange_complete();
        exchange_reverse();
        exchange_missing_final();
        exchange_conflict();
        exchange_conflict_recovery();
        exchange_no_start();
        exchange_final_no_old_anchor();
        exchange_late_final();
        exchange_repeat();
        exchange_format();
        exchange_cancel_guard();
        exchange_neighbor_isolation();
        exchange_cancel_after_complete();
        // Drain any vouchers still held so the wave evidence ends with an
        // empty queue and every posted voucher accounted for.
        invoice_ready = 1;
        repeat (8) @(posedge clk);
        invoice_ready = 0;
        $display("PASS exchange: %0d assertions", assertions);
        $finish;
    end
endmodule
