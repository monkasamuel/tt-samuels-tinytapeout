/*
 * Copyright (c) 2026 Samuel Teoh
 * SPDX-License-Identifier: Apache-2.0
 *
 * Digital single-cell Li-ion / LiPo charge controller.
 * Off-chip comparators report voltage/current/temperature; this chip runs the
 * charge state machine and drives a PWM signal to an external gate driver.
 */

`default_nettype none

module tt_um_monkasamuel_charger #(
    // PWM frequency = f_clk / (256 * PWM_DIV). 10 MHz / 256 = ~39 kHz.  Range 1..256.
    parameter PWM_DIV  = 1,
    // Duty is adjusted by +/-1 once every STEP_DIV PWM periods.          Range 1..256.
    parameter STEP_DIV = 16,
    // Highest duty allowed in PRECHARGE (32/256 = 12.5 %).
    parameter [7:0] PRE_DUTY = 8'd32,
    // i_term / v_rech must stay high for this many whole duty-step intervals in a row
    // before they count (filters comparator glitches from switching ripple). Range 1..15.
    parameter [3:0] FILT_STEPS = 4'd4,
    // Stage timeouts, counted in PWM periods (25.6 us each at 10 MHz).
    parameter TMR_W = 29,
    parameter [TMR_W-1:0] PRE_TIMEOUT = 29'd35_156_250,   // 15 min
    parameter [TMR_W-1:0] CC_TIMEOUT  = 29'd421_875_000,  // 3 h (sized for a 0.6C charge)
    parameter [TMR_W-1:0] CV_TIMEOUT  = 29'd281_250_000   // 2 h
) (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

  // ---------------------------------------------------------------------------
  // 1. Two-flop synchronisers for the asynchronous comparator inputs
  // ---------------------------------------------------------------------------
  reg [7:0] sync1, sync2;
  always @(posedge clk) begin
    if (!rst_n) begin
      sync1 <= 8'd0;
      sync2 <= 8'd0;
    end else begin
      sync1 <= ui_in;
      sync2 <= sync1;
    end
  end

  wire bat_present = sync2[0];  // battery connected
  wire v_pre       = sync2[1];  // V above precharge threshold (3.0 V)
  wire v_full      = sync2[2];  // V at full threshold (4.2 V)
  wire i_high      = sync2[3];  // current above CC target
  wire i_term      = sync2[4];  // current below termination level (~C/10)
  wire over_temp   = sync2[5];  // over-temperature
  wire enable      = sync2[6];  // charger enable
  wire v_rech      = sync2[7];  // V below recharge threshold (~4.1 V); tie low to disable

  // Adapter (input power) detect on uio[0], same 2-flop synchroniser.
  reg adp1, adp2;
  always @(posedge clk) begin
    if (!rst_n) begin
      adp1 <= 1'b0;
      adp2 <= 1'b0;
    end else begin
      adp1 <= uio_in[0];
      adp2 <= adp1;
    end
  end
  wire adapter = adp2;

  // ---------------------------------------------------------------------------
  // 2. Timebase: prescaler -> 8-bit PWM counter -> duty-step counter
  // ---------------------------------------------------------------------------
  reg  [7:0] presc;
  reg  [7:0] pwm_cnt;
  reg  [7:0] step_cnt;

  wire cnt_tick   = (presc == PWM_DIV - 1);             // PWM counter advances
  wire period_end = cnt_tick && (pwm_cnt == 8'hFF);     // last clock of a PWM period
  wire step_tick  = period_end && (step_cnt == STEP_DIV - 1);  // time to adjust duty

  always @(posedge clk) begin
    if (!rst_n) begin
      presc    <= 8'd0;
      pwm_cnt  <= 8'd0;
      step_cnt <= 8'd0;
    end else begin
      presc <= cnt_tick ? 8'd0 : presc + 8'd1;
      if (cnt_tick) pwm_cnt <= pwm_cnt + 8'd1;  // wraps 255 -> 0
      if (period_end) step_cnt <= step_tick ? 8'd0 : step_cnt + 8'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Charge state machine
  // ---------------------------------------------------------------------------
  localparam [2:0] S_IDLE  = 3'd0,
                   S_PRE   = 3'd1,
                   S_CC    = 3'd2,
                   S_CV    = 3'd3,
                   S_DONE  = 3'd4,
                   S_FAULT = 3'd5;

  reg [2:0] state, next_state;
  wire charging     = (state == S_PRE) || (state == S_CC) || (state == S_CV);
  wire state_change = (next_state != state);

  // Glitch filters for the inputs that end (i_term) or restart (v_rech) a charge.
  // *_clean: input has been high on every clock since the last step_tick.
  // *_cnt:   number of consecutive clean step intervals (saturates at FILT_STEPS).
  // Both restart on every state change so only time spent in the current state counts.
  reg       term_clean, rech_clean;
  reg [3:0] term_cnt,   rech_cnt;
  always @(posedge clk) begin
    if (!rst_n || state_change) begin
      term_clean <= 1'b0;
      rech_clean <= 1'b0;
      term_cnt   <= 4'd0;
      rech_cnt   <= 4'd0;
    end else if (step_tick) begin
      term_clean <= 1'b1;
      rech_clean <= 1'b1;
      if (!(term_clean && i_term))  term_cnt <= 4'd0;
      else if (term_cnt != FILT_STEPS) term_cnt <= term_cnt + 4'd1;
      if (!(rech_clean && v_rech))  rech_cnt <= 4'd0;
      else if (rech_cnt != FILT_STEPS) rech_cnt <= rech_cnt + 4'd1;
    end else begin
      if (!i_term) term_clean <= 1'b0;
      if (!v_rech) rech_clean <= 1'b0;
    end
  end
  wire term_ok = (term_cnt == FILT_STEPS);  // current really is below C/10
  wire rech_ok = (rech_cnt == FILT_STEPS);  // cell really has sagged below ~4.1 V

  // Per-stage safety timer: restarts at every state change.
  reg [TMR_W-1:0] stage_tmr;
  reg [TMR_W-1:0] tmr_limit;
  always @(*) begin
    case (state)
      S_PRE:   tmr_limit = PRE_TIMEOUT;
      S_CC:    tmr_limit = CC_TIMEOUT;
      default: tmr_limit = CV_TIMEOUT;
    endcase
  end
  wire timeout = charging && (stage_tmr >= tmr_limit);

  // Anything unsafe while charging sends us to FAULT.
  wire charge_fault = over_temp || !bat_present || timeout;

  always @(*) begin
    next_state = state;
    if (!enable) begin
      next_state = S_IDLE;  // disabling always returns to IDLE (this also clears FAULT)
    end else if (!adapter && state != S_FAULT) begin
      next_state = S_IDLE;  // no input power: nothing to charge from (FAULT stays latched)
    end else begin
      case (state)
        S_IDLE:
          if (over_temp)        next_state = S_FAULT;
          else if (bat_present) next_state = v_pre ? S_CC : S_PRE;
        S_PRE:
          if (charge_fault)     next_state = S_FAULT;
          else if (v_pre)       next_state = S_CC;
        S_CC:
          if (charge_fault)     next_state = S_FAULT;
          else if (v_full)      next_state = S_CV;
        S_CV:
          if (charge_fault)     next_state = S_FAULT;
          else if (term_ok)     next_state = S_DONE;
        S_DONE:
          if (!bat_present)     next_state = S_IDLE;  // battery taken out: ready for the next one
          else if (rech_ok && !over_temp)             // cell sagged: top it up (not while hot)
                                next_state = v_pre ? S_CC : S_PRE;
        S_FAULT:
          next_state = S_FAULT;  // latched until enable is toggled or reset
        default:
          next_state = S_FAULT;  // unreachable codes: fail safe
      endcase
    end
  end

  always @(posedge clk) begin
    if (!rst_n) state <= S_IDLE;
    else        state <= next_state;
  end

  always @(posedge clk) begin
    if (!rst_n || state_change)
      stage_tmr <= {TMR_W{1'b0}};
    else if (charging && period_end && !timeout)
      stage_tmr <= stage_tmr + 1'b1;
  end

  // ---------------------------------------------------------------------------
  // 4. Duty regulation (only changes at the end of a PWM period)
  // ---------------------------------------------------------------------------
  reg [7:0] duty;
  wire duty_max = (duty == 8'hFF);
  wire duty_min = (duty == 8'h00);

  always @(posedge clk) begin
    if (!rst_n || !charging) begin
      duty <= 8'd0;  // soft-start from 0 every time charging begins
    end else if (step_tick) begin
      case (state)
        // Ramp up to the small precharge cap; back off if current is too high.
        S_PRE: if (i_high && !duty_min)      duty <= duty - 8'd1;
               else if (!i_high && duty < PRE_DUTY) duty <= duty + 8'd1;
        // Hold current at the CC target.
        S_CC:  if (i_high) begin if (!duty_min) duty <= duty - 8'd1; end
               else if (!duty_max)           duty <= duty + 8'd1;
        // Hold voltage at 4.2 V, never exceeding the CC current.
        S_CV:  if (v_full || i_high) begin if (!duty_min) duty <= duty - 8'd1; end
               else if (!duty_max)           duty <= duty + 8'd1;
        default: duty <= 8'd0;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // 5. PWM output (registered so it is glitch-free)
  // ---------------------------------------------------------------------------
  reg pwm_q;
  always @(posedge clk) begin
    if (!rst_n) pwm_q <= 1'b0;
    else        pwm_q <= charging && (pwm_cnt < duty);
  end

  // ---------------------------------------------------------------------------
  // 6. Power-path bypass
  // ---------------------------------------------------------------------------
  // While the adapter is present and we are not charging (IDLE, DONE, FAULT), the
  // system runs straight off the adapter and the battery switch is opened so the
  // cell just sits idle. Registered from next_state so it never glitches on a state
  // change; ANDed with the raw adapter pin so unplugging reconnects the battery with
  // only one gate of delay. (Board must still have an ideal diode across the switch.)
  wire next_charging = (next_state == S_PRE) || (next_state == S_CC) || (next_state == S_CV);
  reg  bat_off_q;
  always @(posedge clk) begin
    if (!rst_n) bat_off_q <= 1'b0;  // reset: battery connected
    else        bat_off_q <= adapter && !next_charging;
  end
  wire bat_off = bat_off_q && uio_in[0];

  // ---------------------------------------------------------------------------
  // 7. Outputs
  // ---------------------------------------------------------------------------
  assign uo_out[0]   = pwm_q;
  assign uo_out[1]   = charging;             // charging LED
  assign uo_out[2]   = (state == S_DONE);    // done LED
  assign uo_out[3]   = (state == S_FAULT);   // fault LED
  assign uo_out[6:4] = state;                // debug state code
  assign uo_out[7]   = bat_off;              // bypass: disconnect battery from system

  assign uio_out = 8'b0;
  assign uio_oe  = 8'b0;

  // List all unused inputs to prevent lint warnings
  wire _unused = &{ena, uio_in[7:1], 1'b0};

endmodule
