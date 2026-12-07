# SPDX-FileCopyrightText: © 2026 Samuel Teoh
# SPDX-License-Identifier: Apache-2.0

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, Timer

# Gate-level runs use the real (hours-long) timeouts, so long tests are skipped there.
GL = os.environ.get("GATES") == "yes"

CLK_NS = 100          # 10 MHz clock
PERIOD = 256          # clocks per PWM period (PWM_DIV = 1)

IDLE, PRE, CC, CV, DONE, FAULT = range(6)
NAMES = ["IDLE", "PRECHARGE", "CC", "CV", "DONE", "FAULT"]

# ui_in bit positions
PRESENT, V_PRE, V_FULL, I_HIGH, I_TERM, OVER_TEMP, ENABLE = range(7)


def state(dut):
    return (int(dut.uo_out.value) >> 4) & 0x7


def pwm(dut):
    return int(dut.uo_out.value) & 1


def leds(dut):
    """(charging, done, fault) LED values."""
    v = int(dut.uo_out.value)
    return (v >> 1) & 1, (v >> 2) & 1, (v >> 3) & 1


async def periods(n):
    """Wait n PWM periods (cheap: one simulator callback)."""
    await Timer(n * PERIOD * CLK_NS, unit="ns")


async def start(dut, ui=0):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = ui
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 5)


def bits(*names):
    return sum(1 << n for n in names)


class Battery:
    """Very simple 1 Ah Li-ion cell plus the off-chip comparators.

    Charge current is proportional to PWM duty (like a current-mode buck).
    Open-circuit voltage (OCV) rises with charge; terminal voltage = OCV + I*R.
    Time is compressed: the middle of the charge curve fills quickly.
    """

    I_MAX = 2.0    # A at 100 % duty
    I_CC = 1.0     # CC target (1C)
    I_TERM = 0.1   # termination (C/10)
    R = 0.3        # ohm internal resistance

    def __init__(self, dut, ocv=2.7):
        self.dut = dut
        self.ocv = ocv
        self.i = 0.0
        self.present = True
        self.enable = False
        self.over_temp = False
        self.max_v = 0.0
        self.max_duty = {s: 0 for s in range(6)}
        self.pwm_high_total = 0

    @property
    def v(self):
        return self.ocv + self.i * self.R

    def apply(self):
        v = self.v
        self.dut.ui_in.value = (
            (int(self.present) << PRESENT)
            | (int(v > 3.0) << V_PRE)
            | (int(v >= 4.2) << V_FULL)
            | (int(self.i > self.I_CC) << I_HIGH)
            | (int(self.i < self.I_TERM) << I_TERM)
            | (int(self.over_temp) << OVER_TEMP)
            | (int(self.enable) << ENABLE)
        )

    async def run(self):
        self.apply()
        while True:
            high = 0
            for _ in range(PERIOD):
                await RisingEdge(self.dut.clk)
                high += pwm(self.dut)
            s = state(self.dut)
            self.max_duty[s] = max(self.max_duty[s], high)
            self.pwm_high_total += high
            # physics for one PWM period
            self.i = (high / PERIOD) * self.I_MAX if self.present else 0.0
            k = 0.002 if self.ocv > 3.9 else 0.01   # volts per amp per period
            self.ocv += self.i * k
            self.max_v = max(self.max_v, self.v)
            self.apply()


async def record_states(dut, log):
    log.append(state(dut))
    while True:
        await dut.state.value_change
        s = state(dut)
        if s != log[-1]:
            log.append(s)


async def wait_for_state(dut, target, max_periods):
    for n in range(max_periods):
        if state(dut) == target:
            return n
        await periods(1)
    raise AssertionError(
        f"never reached {NAMES[target]} (stuck in {NAMES[state(dut)]})")


# -----------------------------------------------------------------------------
@cocotb.test()
async def test_reset_idle(dut):
    """After reset: IDLE, PWM low, all LEDs off, unused outputs 0."""
    await start(dut)
    await ClockCycles(dut.clk, 3 * PERIOD)
    assert state(dut) == IDLE
    assert pwm(dut) == 0
    assert leds(dut) == (0, 0, 0)
    assert (int(dut.uo_out.value) >> 7) == 0
    assert int(dut.uio_oe.value) == 0 and int(dut.uio_out.value) == 0


@cocotb.test(skip=GL)
async def test_full_charge(dut):
    """IDLE -> PRECHARGE -> CC -> CV -> DONE with a battery model."""
    await start(dut)
    bat = Battery(dut, ocv=2.7)
    log = []
    cocotb.start_soon(record_states(dut, log))
    cocotb.start_soon(bat.run())

    # Not enabled yet: must sit in IDLE with no PWM.
    await periods(10)
    assert state(dut) == IDLE and bat.pwm_high_total == 0

    bat.enable = True
    bat.apply()

    await wait_for_state(dut, PRE, 5)
    assert leds(dut) == (1, 0, 0)
    t_pre = await wait_for_state(dut, CC, 290)
    t_cc = await wait_for_state(dut, CV, 590)
    t_cv = await wait_for_state(dut, DONE, 990)
    dut._log.info(f"PRE->CC after ~{t_pre} periods, CC->CV ~{t_cc}, CV->DONE ~{t_cv}")
    dut._log.info(f"max duty per state: { {NAMES[s]: d for s, d in bat.max_duty.items()} }")
    dut._log.info(f"peak battery voltage {bat.max_v:.3f} V, final current {bat.i:.3f} A")

    await periods(4)
    assert state(dut) == DONE
    assert leds(dut) == (0, 1, 0)
    total_before = bat.pwm_high_total
    await periods(5)
    assert bat.pwm_high_total == total_before, "PWM must be off in DONE"

    assert log == [IDLE, PRE, CC, CV, DONE], [NAMES[s] for s in log]
    assert bat.max_duty[PRE] <= 32, "precharge duty cap exceeded"
    assert bat.max_v < 4.25, f"CV let battery reach {bat.max_v:.3f} V"
    assert bat.i < Battery.I_TERM


@cocotb.test()
async def test_over_temp_fault(dut):
    """Over-temperature while charging -> FAULT; latched until enable toggles."""
    await start(dut, ui=bits(PRESENT, ENABLE))          # low battery -> PRECHARGE
    await ClockCycles(dut.clk, 10)
    assert state(dut) == PRE

    dut.ui_in.value = bits(PRESENT, ENABLE, OVER_TEMP)
    await ClockCycles(dut.clk, 10)
    assert state(dut) == FAULT
    assert leds(dut) == (0, 0, 1)

    # Temperature recovers, but the fault must stay latched and PWM off.
    dut.ui_in.value = bits(PRESENT, ENABLE)
    for _ in range(2 * PERIOD):
        await RisingEdge(dut.clk)
        assert pwm(dut) == 0
    assert state(dut) == FAULT

    # Toggle enable to clear.
    dut.ui_in.value = bits(PRESENT)
    await ClockCycles(dut.clk, 10)
    assert state(dut) == IDLE
    dut.ui_in.value = bits(PRESENT, ENABLE)
    await ClockCycles(dut.clk, 10)
    assert state(dut) == PRE


@cocotb.test()
async def test_battery_removed_fault(dut):
    """Battery pulled out during CC -> FAULT."""
    await start(dut, ui=bits(PRESENT, V_PRE, ENABLE))   # >3.0 V -> straight to CC
    await ClockCycles(dut.clk, 10)
    assert state(dut) == CC

    dut.ui_in.value = bits(V_PRE, ENABLE)               # PRESENT dropped
    await ClockCycles(dut.clk, 10)
    assert state(dut) == FAULT
    assert pwm(dut) == 0


@cocotb.test(skip=GL)
async def test_timeout_fault(dut):
    """Dead cell never reaches 3.0 V -> PRECHARGE times out (300 periods in sim)."""
    await start(dut, ui=bits(PRESENT, ENABLE))
    await ClockCycles(dut.clk, 10)
    assert state(dut) == PRE

    await periods(290)
    assert state(dut) == PRE, "timed out too early"
    await periods(15)
    assert state(dut) == FAULT
    assert leds(dut) == (0, 0, 1)
