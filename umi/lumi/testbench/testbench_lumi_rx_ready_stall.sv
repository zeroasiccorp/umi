// SPDX-License-Identifier: Apache-2.0
`timescale 1ns/1ps
`default_nettype none

// Drive a merged burst directly into the receiver. A registered beat must not
// be lost when the downstream consumer stalls with a partly full buffer.
module testbench_lumi_rx_ready_stall;
    parameter IOW = 64;
    parameter DW = 128;
    parameter PACKETS = 2;
    parameter RESPONSE = 0;
    parameter STALL = 1;
    parameter STALL_AT = 0; // Number of packets to accept before applying backpressure
    localparam BYTES = DW/8;
    localparam LINK_BYTES = IOW/8;
    localparam HEADER = RESPONSE ? 12 : 20;
    localparam BEATS = (HEADER + PACKETS*BYTES + LINK_BYTES-1)/LINK_BYTES;
    localparam [31:0] CMD = ((BYTES-1) << 8) | (RESPONSE ? 32'h02 : 32'h05);
    localparam [7:0] LINK_WIDTH = $clog2(LINK_BYTES);

    reg clk = 0;
    always #5 clk = ~clk;
    reg nreset = 0;
    reg phy_valid = 0;
    reg [IOW-1:0] phy_data = 0;
    wire phy_ready;
    wire req_valid, resp_valid;
    wire [31:0] req_cmd, resp_cmd;
    wire [63:0] req_dst, req_src, resp_dst;
    wire [DW-1:0] req_data, resp_data;
    reg out_ready = 1;
    reg stalled = 0;
    wire out_valid = RESPONSE ? resp_valid : req_valid;
    wire [31:0] out_cmd = RESPONSE ? resp_cmd : req_cmd;
    wire [63:0] out_dst = RESPONSE ? resp_dst : req_dst;
    wire [DW-1:0] out_data = RESPONSE ? resp_data : req_data;

    lumi_rx_ready #(.IOW(IOW), .DW(DW), .AW(64)) dut (
        .clk(clk), .nreset(nreset), .csr_en(1'b1), .csr_iowidth(LINK_WIDTH),
        .vss(1'b0), .vdd(1'b1), .ioclk(clk), .ionreset(nreset),
        .phy_rxdata(phy_data), .phy_rxvld(phy_valid), .phy_rxrdy(phy_ready),
        .umi_req_out_cmd(req_cmd), .umi_req_out_dstaddr(req_dst),
        .umi_req_out_srcaddr(req_src), .umi_req_out_data(req_data),
        .umi_req_out_valid(req_valid), .umi_req_out_ready(out_ready),
        .umi_resp_out_cmd(resp_cmd), .umi_resp_out_dstaddr(resp_dst),
        .umi_resp_out_data(resp_data), .umi_resp_out_valid(resp_valid),
        .umi_resp_out_ready(out_ready)
    );

    reg [BEATS*IOW-1:0] stream;
    integer beat, k;
    integer received = 0;
    integer blocked = 0;

    initial begin
        stream = 0;
        stream[0+:32] = CMD;
        stream[32+:64] = 64'h1000;
        if (!RESPONSE)
            stream[96+:64] = 64'h4000;
        for (k = 0; k < PACKETS*BYTES; k = k+1)
            stream[(HEADER+k)*8+:8] = k+1;

        repeat (3) @(negedge clk);
        nreset = 1;
        phy_valid = 1;
        for (beat = 0; beat < BEATS; beat = beat+1) begin
            phy_data = stream[beat*IOW+:IOW];
            @(posedge clk);
            while (!phy_ready) @(posedge clk);
            @(negedge clk);
        end
        phy_valid = 0;
        repeat (20) @(negedge clk);
        if (received != PACKETS)
            $fatal(1, "Received %0d of %0d packets", received, PACKETS);
        if (blocked != STALL)
            $fatal(1, "Blocked for %0d cycles, expected %0d", blocked, STALL);
        $display("PASS (%0d packets, IOW=%0d, DW=%0d, response=%0d, stall=%0d)",
                 PACKETS, IOW, DW, RESPONSE, STALL);
        $finish;
    end

    initial begin
        if (STALL != 0) begin
            wait (nreset);
            wait (received == STALL_AT);
            @(negedge clk);
            out_ready = 0;
            wait (out_valid);
            repeat (STALL) @(posedge clk);
            @(negedge clk);
            out_ready = 1;
        end
    end

    function [DW-1:0] expected_data(input integer index);
        integer j;
        for (j = 0; j < BYTES; j = j+1)
            expected_data[j*8+:8] = index*BYTES+j+1;
    endfunction

    always @(posedge clk) begin
        if (nreset && (RESPONSE ? req_valid : resp_valid) !== 1'b0)
            $fatal(1, "Unexpected packet on the other channel");
        if (stalled && out_valid !== 1'b1)
            $fatal(1, "VALID dropped while packet %0d was stalled", received);
        stalled <= nreset && out_valid && !out_ready;
        // Check the entire packet on every valid cycle, including while stalled.
        if (nreset && out_valid) begin
            if (received >= PACKETS || out_cmd !== CMD ||
                out_dst !== 64'h1000 + received*BYTES ||
                (!RESPONSE && req_src !== 64'h4000 + received*BYTES) ||
                out_data !== expected_data(received))
                $fatal(1, "Packet %0d: dst=%h data=%h expected=%h",
                       received, out_dst, out_data, expected_data(received));
            if (out_ready)
                received = received+1;
            else
                blocked = blocked+1;
        end
    end

    initial begin
        #4000;
        $fatal(1, "Timed out");
    end
endmodule

`default_nettype wire
