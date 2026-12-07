`default_nettype none
`timescale 1ns / 1ps

/* This testbench just instantiates the module and makes some convenient wires
   that can be driven / tested by the cocotb test.py.
*/
module tb ();

  // Dump the signals to a FST file. You can view it with gtkwave or surfer.
  initial begin
    $dumpfile("tb.fst");
    $dumpvars(0, tb);
    #1;
  end

  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  reg [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;
`ifdef GL_TEST
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

  // Debug convenience wires (visible in the waveform)
  wire       pwm   = uo_out[0];
  wire [2:0] state = uo_out[6:4];

`ifdef GL_TEST
  tt_um_monkasamuel_charger user_project (
`else
  // RTL sim: shrink step rate and timeouts (in PWM periods) so tests run fast.
  tt_um_monkasamuel_charger #(
      .STEP_DIV   (1),
      .PRE_TIMEOUT(29'd300),
      .CC_TIMEOUT (29'd600),
      .CV_TIMEOUT (29'd1000)
  ) user_project (
`endif
`ifdef GL_TEST
      .VPWR(VPWR),
      .VGND(VGND),
`endif
      .ui_in  (ui_in),
      .uo_out (uo_out),
      .uio_in (uio_in),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (ena),
      .clk    (clk),
      .rst_n  (rst_n)
  );

endmodule
