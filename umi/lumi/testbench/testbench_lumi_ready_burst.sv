`timescale 1ns/1ps
`default_nettype none

module testbench_lumi_ready_burst;

    parameter IOW = 128;
    parameter DW = 128;
    localparam AW = 64;
    localparam [7:0] CSR_IOWIDTH = $clog2(IOW/8);

    reg clk = 0;
    always #5 clk = ~clk;

    reg nreset = 0;
    reg in_valid = 0;
    wire in_ready;
    reg [31:0] in_cmd = 0;
    reg [AW-1:0] in_dstaddr = 0, in_srcaddr = 0;
    reg [DW-1:0] in_data = 0;
    wire [IOW-1:0] phy_data;
    wire phy_valid, phy_ready;
    wire req_ready, resp_ready, req_valid, resp_valid;
    wire [31:0] req_cmd, resp_cmd;
    wire [AW-1:0] req_dstaddr, resp_dstaddr, req_srcaddr;
    wire [DW-1:0] req_data, resp_data;
    integer accepted = 0, received = 0, bytes = DW/8, k;
    reg no_burst, read_only, read_resp = 0;

    // +read_resp sends read responses in place of posted writes.
    assign in_ready = read_resp ? resp_ready : req_ready;
    wire out_valid = read_resp ? resp_valid : req_valid;
    wire [31:0] out_cmd = read_resp ? resp_cmd : req_cmd;
    wire [AW-1:0] out_dstaddr = read_resp ? resp_dstaddr : req_dstaddr;
    wire [DW-1:0] out_data = read_resp ? resp_data : req_data;

    lumi_tx_ready #(.IOW(IOW), .DW(DW), .AW(AW)) tx (
        .clk(clk), .nreset(nreset), .csr_en(1'b1), .csr_iowidth(CSR_IOWIDTH),
        .vss(1'b0), .vdd(1'b1), .ioclk(clk), .ionreset(nreset),
        .umi_req_in_valid(in_valid && !read_resp), .umi_req_in_ready(req_ready),
        .umi_req_in_cmd(in_cmd), .umi_req_in_dstaddr(in_dstaddr),
        .umi_req_in_srcaddr(in_srcaddr), .umi_req_in_data(in_data),
        .umi_resp_in_valid(in_valid && read_resp), .umi_resp_in_ready(resp_ready),
        .umi_resp_in_cmd(in_cmd), .umi_resp_in_dstaddr(in_dstaddr),
        .umi_resp_in_data(in_data),
        .phy_txdata(phy_data), .phy_txvld(phy_valid), .phy_txrdy(phy_ready)
    );

    lumi_rx_ready #(.IOW(IOW), .DW(DW), .AW(AW)) rx (
        .clk(clk), .nreset(nreset), .csr_en(1'b1), .csr_iowidth(CSR_IOWIDTH),
        .vss(1'b0), .vdd(1'b1), .ioclk(clk), .ionreset(nreset),
        .phy_rxdata(phy_data), .phy_rxvld(phy_valid), .phy_rxrdy(phy_ready),
        .umi_req_out_valid(req_valid), .umi_req_out_ready(1'b1),
        .umi_req_out_cmd(req_cmd), .umi_req_out_dstaddr(req_dstaddr),
        .umi_req_out_srcaddr(req_srcaddr), .umi_req_out_data(req_data),
        .umi_resp_out_valid(resp_valid), .umi_resp_out_ready(1'b1),
        .umi_resp_out_cmd(resp_cmd), .umi_resp_out_dstaddr(resp_dstaddr),
        .umi_resp_out_data(resp_data)
    );

    function [31:0] command(input integer index);
        // cmd[22] is EOM; full-width packets with equal headers and EOM low can be merged.
        command = ((bytes-1) << 8) | (read_only ? 32'h01 : read_resp ? 32'h02 : 32'h05) |
                  ((read_only || no_burst || index == 2) ? 32'h00400000 : 32'h0);
    endfunction

    function [DW-1:0] payload(input integer index);
        integer j;
        for (j = 0; j < DW/8; j = j + 1)
            payload[j*8+:8] = (j < bytes) ? bytes*index + j + 1 : 0;
    endfunction

    // Bytes above the packet length are not defined.
    reg [DW-1:0] out_masked;
    always @(*)
        for (k = 0; k < DW/8; k = k + 1)
            out_masked[k*8+:8] = (k < bytes) ? out_data[k*8+:8] : 8'h0;

    always @(posedge clk) if (nreset) begin
        if (in_valid && in_ready)
            accepted = accepted + 1;
        if (read_resp ? req_valid : resp_valid)
            $fatal(1, "Packet on the wrong output");
        if (out_valid) begin
            if (received >= 3 || out_cmd !== command(received) ||
                out_dstaddr !== (64'h1000 + bytes*received) ||
                (!read_resp && req_srcaddr !== (64'h4000 + bytes*received)) ||
                (!read_only && out_masked !== payload(received)))
                $fatal(1, "Packet %0d mismatch: cmd=%h da=%h sa=%h data=%h",
                       received, out_cmd, out_dstaddr, req_srcaddr, out_data);
            received = received + 1;
        end
    end

    task send_packet(input integer index);
        begin
            in_cmd = command(index);
            in_dstaddr = 64'h1000 + bytes*index;
            in_srcaddr = 64'h4000 + bytes*index;
            in_data = payload(index);
            in_valid = 1;
            @(posedge clk);
            while (!in_ready) @(posedge clk);
            @(negedge clk);
            in_valid = 0;
        end
    endtask

    initial begin
        no_burst = $test$plusargs("no_burst");
        read_only = $test$plusargs("read_only");
        read_resp = $test$plusargs("read_resp");
        if ($test$plusargs("short")) bytes = 4;
        repeat (5) @(negedge clk);
        nreset = 1;
        repeat (5) @(negedge clk);
        send_packet(0);
        if (read_only) repeat (8) @(negedge clk);
        send_packet(1);
        // A new header follows the idle gap after the matching-header burst.
        repeat (8) @(negedge clk);
        send_packet(2);
        repeat (80) @(negedge clk);
        if (accepted != 3 || received != 3)
            $fatal(1, "Accepted %0d packets, received %0d", accepted, received);
        $display("TB PASS: accepted %0d packets, received %0d", accepted, received);
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Timeout");
    end

endmodule

`default_nettype wire
