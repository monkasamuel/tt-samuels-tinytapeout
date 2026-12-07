<!---
This file is used to generate your project datasheet.
-->

## How it works

This is the "brain" of a single-cell Li-ion/LiPo charger. The power stage (e.g. a buck converter), the
voltage/current/temperature comparators and the MOSFET gate driver are off-chip. The chip reads the
comparator outputs, decides which charging phase the cell is in, and outputs a PWM signal.

**Inputs** are passed through 2-flop synchronisers because the comparators are not clocked by the chip's clock.
The two inputs that end or restart a charge (`ui[4]` current below C/10 and `ui[7]` below recharge threshold)
are also glitch-filtered: they only count after staying high for every clock of `FILT_STEPS` (default 4) whole
duty-step intervals in a row (about 1.6 ms at 10 MHz), so switching ripple on the comparators can't end a charge early.

**PWM:** an 8-bit counter is compared with an 8-bit duty value. At 10 MHz the PWM frequency is
10 MHz / 256 ≈ 39 kHz (`PWM_DIV` parameter divides it further). Duty only changes at the end of a period.
Every `STEP_DIV` (default 16) PWM periods, the duty steps by ±1 according to the active phase.

**State machine** (state code shown on `uo[6:4]`):

| Code | State     | PWM / duty behaviour                                    | Leaves when                          |
|------|-----------|---------------------------------------------------------|--------------------------------------|
| 0    | IDLE      | off                                                     | enabled + adapter + battery → PRECHARGE (or CC if V > 3.0 V) |
| 1    | PRECHARGE | ramps up to a 12.5 % cap (`PRE_DUTY`)                   | V > 3.0 V → CC                       |
| 2    | CC        | step down if current above target, else step up         | V reaches 4.2 V → CV                 |
| 3    | CV        | step down if V ≥ 4.2 V (or current too high), else up   | current < C/10 (filtered) → DONE     |
| 4    | DONE      | off                                                     | battery removed → IDLE; V < 4.1 V (`ui[7]`, filtered, not over-temp) → CC/PRECHARGE |
| 5    | FAULT     | off                                                     | only reset or toggling enable        |

FAULT is entered from PRECHARGE/CC/CV on over-temperature, battery removal, or a stage timeout
(defaults: 15 min precharge, 3 h CC, 2 h CV), and from IDLE on over-temperature while the adapter is present.
Pulling enable low returns to IDLE from any state. Unplugging the adapter (`uio[0]` low) returns to IDLE
from any state except FAULT, which stays latched.

**Power-path bypass:** `uo[7]` drives an external switch between the battery and the system (the device being
powered). It goes high, disconnecting the battery, whenever the adapter is present and the chip is not charging
(IDLE, DONE or FAULT). Then the device runs straight off the adapter and the full cell just sits idle instead of
being drained and topped up over and over. While charging, the battery stays connected. `uo[7]` drops within one
gate delay of the adapter pin going low, so the battery takes over again at once. It is low during reset.

## How to test

1. Reset the chip with a 10 MHz clock running. `uo[6:4]` should read 0 (IDLE) and all LEDs are off.
2. Drive the inputs from switches (or comparators): set `uio[0]` (adapter present), `ui[0]` (battery present)
   and `ui[6]` (enable). Without `uio[0]` the chip stays in IDLE.
   With `ui[1]` low the chip enters PRECHARGE (state 1, charging LED on) and PWM pulses appear on `uo[0]`.
3. Set `ui[1]` → CC (state 2). Set `ui[3]` and watch the PWM duty shrink; clear it and the duty grows.
4. Set `ui[2]` → CV (state 3). Set `ui[4]` and hold it → DONE after ~2 ms (state 4, done LED, PWM stops).
   Clear `ui[2]` and `ui[4]`, then set `ui[7]` → after ~2 ms the chip recharges (back to CC, state 2).
5. Set `ui[5]` (over-temp) while charging → FAULT (state 5, fault LED). Toggle `ui[6]` to clear.
6. Bypass: with `uio[0]` (adapter) high, `uo[7]` is high in IDLE/DONE/FAULT and low while charging.
   Clear `uio[0]`: `uo[7]` goes low immediately and nothing charges until it is set again.

In simulation (`make -C test`) a cocotb battery model runs the full charge cycle and the fault cases.

## External hardware

- Comparators for battery voltage (3.0 V, 4.1 V recharge, 4.2 V), charge current (CC target, C/10) and temperature.
  The design is sized for a **0.6C** charge (e.g. 600 mA for a 1000 mAh cell): set the `ui[3]` threshold there.
  The 3 h CC timeout leaves about 2x margin at 0.6C; don't go much below 0.5C or a healthy cell may time out.
  If you don't want automatic recharge, tie `ui[7]` low.
- Buck converter (or similar) with a gate driver taking the PWM on `uo[0]`
- Three LEDs (charging, done, fault)
- Adapter detect on `uio[0]` (e.g. a divider from the input supply). Tie it high if you don't need bypass.
- Power path: a P-MOSFET (or load switch) from battery to system, turned off by `uo[7]` through a driver, with an
  **ideal diode (or the FET's body diode) from battery to system** so the device never loses power when the
  adapter is pulled, regardless of what the chip is doing. The adapter feeds the system through its own diode.

**Warning:** Li-ion cells can catch fire if overcharged. Always add independent hardware protection
(protection IC / fuse); do not rely on this chip alone.
