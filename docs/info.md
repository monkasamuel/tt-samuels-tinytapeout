<!---
This file is used to generate your project datasheet.
-->

## How it works

This is the "brain" of a single-cell Li-ion/LiPo charger. The power stage (e.g. a buck converter), the
voltage/current/temperature comparators and the MOSFET gate driver are off-chip. The chip reads the
comparator outputs, decides which charging phase the cell is in, and outputs a PWM signal.

**Inputs** are passed through 2-flop synchronisers because the comparators are not clocked by the chip's clock.

**PWM:** an 8-bit counter is compared with an 8-bit duty value. At 10 MHz the PWM frequency is
10 MHz / 256 ≈ 39 kHz (`PWM_DIV` parameter divides it further). Duty only changes at the end of a period.
Every `STEP_DIV` (default 16) PWM periods, the duty steps by ±1 according to the active phase.

**State machine** (state code shown on `uo[6:4]`):

| Code | State     | PWM / duty behaviour                                    | Leaves when                          |
|------|-----------|---------------------------------------------------------|--------------------------------------|
| 0    | IDLE      | off                                                     | enabled + battery → PRECHARGE (or CC if V > 3.0 V) |
| 1    | PRECHARGE | ramps up to a 12.5 % cap (`PRE_DUTY`)                   | V > 3.0 V → CC                       |
| 2    | CC        | step down if current above target, else step up         | V reaches 4.2 V → CV                 |
| 3    | CV        | step down if V ≥ 4.2 V (or current too high), else up   | current < C/10 → DONE                |
| 4    | DONE      | off                                                     | battery removed → IDLE               |
| 5    | FAULT     | off                                                     | only reset or toggling enable        |

FAULT is entered from PRECHARGE/CC/CV on over-temperature, battery removal, or a stage timeout
(defaults: 30 min precharge, 2 h CC, 2 h CV), and from IDLE on over-temperature.
Pulling enable low returns to IDLE from any state.

## How to test

1. Reset the chip with a 10 MHz clock running. `uo[6:4]` should read 0 (IDLE) and all LEDs are off.
2. Drive the inputs from switches (or comparators): set `ui[0]` (present) and `ui[6]` (enable).
   With `ui[1]` low the chip enters PRECHARGE (state 1, charging LED on) and PWM pulses appear on `uo[0]`.
3. Set `ui[1]` → CC (state 2). Set `ui[3]` and watch the PWM duty shrink; clear it and the duty grows.
4. Set `ui[2]` → CV (state 3). Set `ui[4]` → DONE (state 4, done LED, PWM stops).
5. Set `ui[5]` (over-temp) while charging → FAULT (state 5, fault LED). Toggle `ui[6]` to clear.

In simulation (`make -C test`) a cocotb battery model runs the full charge cycle and the fault cases.

## External hardware

- Comparators for battery voltage (3.0 V, 4.2 V), charge current (CC target, C/10) and temperature
- Buck converter (or similar) with a gate driver taking the PWM on `uo[0]`
- Three LEDs (charging, done, fault)

**Warning:** Li-ion cells can catch fire if overcharged. Always add independent hardware protection
(protection IC / fuse); do not rely on this chip alone.
