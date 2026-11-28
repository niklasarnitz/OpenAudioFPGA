// SPDX-License-Identifier: GPL-3.0-only
`timescale 1ns/1ps
// Build with Verilator --binary --timing against the generated gateware/openaudio_soc.v.
// Run with +build=<eight hex digits from the B-only manifest>.
module tb_ss1;
    reg clk = 0, sck = 0, cs_n = 1, mosi = 0;
    wire miso;
    wire [3:0] reset_release;
    wire [2:0] io_enable;
    wire [1:0] mdio;
    wire [26:0] adda;
    wire [4:0] ha;
    always #10 clk = ~clk;
    openaudio_soc dut (.clk_sys(clk), .spibone_clk(sck), .spibone_cs_n(cs_n),
        .spibone_mosi(mosi), .spibone_miso(miso), .wing_status(32'h1),
        .wing_reset_release(reset_release), .wing_io_enable(io_enable), .wing_mdio(mdio),
        .wing_adda(adda), .wing_ha(ha),
        .wing_clk_audio_count(32'h11223344), .wing_clk_ref_count(32'h55667788),
        .wing_clk_rmii_count(32'h99aabbcc), .wing_dsp_bclk_count(32'hddeeff00));

    task byte_io(input [7:0] data, output reg [7:0] got);
        integer bit_index;
        begin
            for (bit_index = 7; bit_index >= 0; bit_index = bit_index - 1) begin
                mosi = data[bit_index];
                #250; sck = 1; got[bit_index] = miso;
                #250; sck = 0;
            end
        end
    endtask

    task header(input [7:0] command, input [31:0] address);
        reg [7:0] ignored;
        begin
            cs_n = 0;
            byte_io(command, ignored);
            byte_io(address[31:24], ignored); byte_io(address[23:16], ignored);
            byte_io(address[15:8], ignored); byte_io(address[7:0], ignored);
        end
    endtask

    task response(input [7:0] expected);
        integer i;
        reg [7:0] got;
        begin
            got = 8'hff;
            for (i = 0; i < 16 && got == 8'hff; i = i + 1) byte_io(8'h00, got);
            if (got !== expected) $fatal(1, "SPIBone response: %h not %h", got, expected);
        end
    endtask

    task read_word(input [31:0] address, input [31:0] expected);
        reg [31:0] got;
        begin
            header(8'h01, address);
            response(8'h01);
            byte_io(0, got[31:24]); byte_io(0, got[23:16]);
            byte_io(0, got[15:8]); byte_io(0, got[7:0]);
            cs_n = 1; #500;
            if (got !== expected) $fatal(1, "CSR %h: %h not %h", address, got, expected);
        end
    endtask

    task write_word(input [31:0] address, input [31:0] value);
        begin
            header(8'h00, address);
            byte_io(value[31:24], ignored); byte_io(value[23:16], ignored);
            byte_io(value[15:8], ignored); byte_io(value[7:0], ignored);
            response(8'h00);
            cs_n = 1; #500;
        end
    endtask

    reg [7:0] ignored;
    reg [31:0] build_id;
    initial begin
        if (!$value$plusargs("build=%h", build_id)) $fatal(1, "Expected +build=<build ID>");
        #1000;
        if (reset_release !== 4'b1111) $fatal(1, "DSP resets must power up released, as stock");
        if (io_enable !== 0) $fatal(1, "W9/sync/L5 pad enables must power up low");
        if (mdio !== 0) $fatal(1, "MDC/MDIO must power up low, as stock");
        if (adda !== 0 || ha !== 0) $fatal(1, "converters must power up reset, muted, FSYNC off and SS3 closed");
        read_word(32'h1800, 32'h57494e47);
        read_word(32'h1804, 32'h00020000);
        read_word(32'h1808, build_id);
        read_word(32'h180c, 32'h000000ff);
        read_word(32'h1810, 32'h00000001);
        read_word(32'h1820, 32'h00000000);
        read_word(32'h1824, 32'h11223344);
        read_word(32'h1828, 32'h55667788);
        read_word(32'h182c, 32'h99aabbcc);
        read_word(32'h1830, 32'hddeeff00);
        write_word(32'h1814, 32'h00000004);
        if (reset_release !== 4'b0100) $fatal(1, "all four DSP resets, DSP3 included, are host-controlled");
        read_word(32'h1814, 32'h00000004);
        write_word(32'h1814, 32'h0000000f);
        if (reset_release !== 4'b1111) $fatal(1, "DSP reset release write failed");
        if (io_enable !== 0) $fatal(1, "a DSP reset write must not enable W9/sync/L5 pads");
        write_word(32'h1820, 32'h00000001);
        if (io_enable !== 3'b001) $fatal(1, "wing_io_enable bit 0 is the W9 enable");
        write_word(32'h1820, 32'h00000003);
        if (io_enable !== 3'b011) $fatal(1, "wing_io_enable bit 1 is the sync enable");
        write_word(32'h1820, 32'h00000007);
        if (io_enable !== 3'b111) $fatal(1, "wing_io_enable bit 2 is the L5 enable");
        read_word(32'h1820, 32'h00000007);
        write_word(32'h1820, 32'h00000000);
        if (io_enable !== 0) $fatal(1, "clearing wing_io_enable must hold the pads low again");
        read_word(32'h1834, 32'h00000000);
        write_word(32'h1834, 32'h00000002);
        if (mdio !== 2'b10) $fatal(1, "wing_mdio bit 1 is MDIO (AB10), bit 0 MDC (AA10)");
        write_word(32'h1834, 32'h00000001);
        if (mdio !== 2'b01) $fatal(1, "wing_mdio bit 0 is MDC (AA10)");
        write_word(32'h1834, 32'h00000000);
        if (mdio !== 0 || io_enable !== 0) $fatal(1, "MDIO writes must not touch other pads");
        read_word(32'h1838, 32'h00000000);
        write_word(32'h1838, 32'h06041140);
        if (adda !== 27'h6041140) $fatal(1, "wing_adda bits 6, 8, 12, 18, 25, 26 at the stock creg0 positions");
        read_word(32'h1838, 32'h06041140);
        write_word(32'h1838, 32'h00000000);
        read_word(32'h183c, 32'h00000000);
        write_word(32'h183c, 32'h0000001b);
        if (ha !== 5'h1b || adda !== 0) $fatal(1, "wing_ha holds the stock bank-3 value, independent of wing_adda");
        read_word(32'h183c, 32'h0000001b);
        write_word(32'h183c, 32'h00000000);
        if (ha !== 0 || mdio !== 0 || io_enable !== 0) $fatal(1, "converter writes must not touch other pads");
        $display("SS1: WING identity, READY, reset mask, pad enables, clock counters, MDIO and converter CSRs passed");
        $finish;
    end
endmodule
