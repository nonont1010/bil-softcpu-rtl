// SPDX-License-Identifier: GPL-3.0-or-later
// A short output buffer must not truncate the longer ECP5 2x2 bank sweep.
`timescale 1ns / 1ps
module bilisa_bank_scrub;
  logic clk = 0, rst_n = 0, zero = 0, verified;
  always #1 clk = ~clk;

  bil_bilisa_top #(
      .MAX_PAGES(1), .OUT_DEPTH(256), .XL_M_MAX(16), .XL_N_MAX(16), .XL_K_MAX(64),
      .XL_PE_R(2), .XL_PE_C(2), .XL_BRAM(1), .XL_ARRAY(1)
  ) dut (
      .clk(clk), .rst_n(rst_n), .zeroize_i(zero), .zero_verified_o(verified),
      .begin_i(0), .commit_i(0), .run_i(0), .ld_valid_i(0), .ld_data_i(0),
      .tariff_i(0), .caps_i(0), .max_cycles_i(0), .max_out_i(0), .max_pages_i(0),
      .entry_i(0), .dbg_reg_i(0), .dbg_mem_addr_i(0), .dbg_out_addr_i(0)
  );

  int writes = 0, scrubs = 0;
  always @(posedge clk) begin
    if (dut.clr_out_we) begin
      if (writes >= 256 || dut.clr_addr != writes) $fatal(1, "unexpected output write");
      writes++;
    end
    if (dut.u_core.scrub_i) begin
      if (scrubs >= 512 || dut.u_core.scrub_row_i != scrubs) $fatal(1, "bad scrub row");
      scrubs++;
    end
  end

  // Seed private rows directly, including the rows beyond the output extent.
  // Repeat with clean RAM so the second ZERO has no dirty page to clear.
  `define BANK dut.u_core.g_xl_bram.u_xl_bram
  for (genvar i = 0; i < 2; i++) begin : lane
    always @(posedge zero) begin
      for (int row = 0; row < 512; row++) begin
        `BANK.g_a_bank[i].mem[row] = 8'ha5;
        `BANK.g_b_bank[i].mem[row] = 8'h5a;
      end
      @(posedge verified);
      for (int row = 0; row < 512; row++)
        if (`BANK.g_a_bank[i].mem[row] !== '0 || `BANK.g_b_bank[i].mem[row] !== '0)
          $fatal(1, "operand residue in lane %0d row %0d", i, row);
    end
    for (genvar j = 0; j < 2; j++) begin : col
      always @(posedge zero) begin
        for (int row = 0; row < 64; row++)
          `BANK.g_acc_r[i].g_acc_c[j].mem[row] = 32'hdeadbeef;
        @(posedge verified);
        for (int row = 0; row < 64; row++)
          if (`BANK.g_acc_r[i].g_acc_c[j].mem[row] !== '0)
            $fatal(1, "accumulator residue in lane %0d,%0d row %0d", i, j, row);
      end
    end
  end
  `undef BANK

  initial begin
    repeat (3) @(negedge clk);
    rst_n = 1;
    repeat (2) begin
      writes = 0;
      scrubs = 0;
      zero = 1;
      @(negedge clk);
      zero = 0;
      if (verified) $fatal(1, "stale verification");
      repeat (16000) @(negedge clk);
      if (!verified || writes != 256 || scrubs != 512)
        $fatal(1, "verified=%0b output writes=%0d scrub rows=%0d", verified, writes, scrubs);
    end
    $display("PASS bank scrub, 512 rows and 256 output writes");
    $finish;
  end
endmodule
