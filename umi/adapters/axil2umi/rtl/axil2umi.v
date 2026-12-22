/*******************************************************************************
 * Copyright 2023 Zero ASIC Corporation
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 *
 * ----
 *
 * Documentation:
 * - AXI4-Lite to UMI converter
 *
 * - Both directions address the bus aligned word: data lane k is byte
 *   (ADDR aligned down to DW/8) + k, as in AXI.
 *
 * - UMI has no byte mask, so a write becomes one UMI write (SIZE=0) per
 *   contiguous run of WSTRB bits, lowest run first, one outstanding at
 *   a time. B is sent when all runs are answered and carries the worst
 *   UMI error. A write with WSTRB=0 sends no UMI request; B is OKAY.
 *
 * - A read is one UMI read of the whole aligned word.
 *
 ******************************************************************************/

`default_nettype wire

module axil2umi #(
    parameter CW    = 32,   // command width
    parameter AW    = 64,   // address width
    parameter DW    = 64,   // umi packet width
    parameter IDW   = 16    // chip ID width
)
(
    input               clk,
    input               nreset,
    input  [IDW-1:0]    chipid,
    input  [15:0]       local_routing,

    // AXI4Lite Interface
    input  [AW-1:0]     axi_awaddr,
    input  [2:0]        axi_awprot,
    input               axi_awvalid,
    output              axi_awready,

    input  [DW-1:0]     axi_wdata,
    input  [(DW/8)-1:0] axi_wstrb,
    input               axi_wvalid,
    output              axi_wready,

    output [1:0]        axi_bresp,
    output              axi_bvalid,
    input               axi_bready,

    input  [AW-1:0]     axi_araddr,
    input  [2:0]        axi_arprot,
    input               axi_arvalid,
    output              axi_arready,

    output [DW-1:0]     axi_rdata,
    output [1:0]        axi_rresp,
    output              axi_rvalid,
    input               axi_rready,

    // Host port
    output              uhost_req_valid,
    output [CW-1:0]     uhost_req_cmd,
    output [AW-1:0]     uhost_req_dstaddr,
    output [AW-1:0]     uhost_req_srcaddr,
    output [DW-1:0]     uhost_req_data,
    input               uhost_req_ready,

    input               uhost_resp_valid,
    input  [CW-1:0]     uhost_resp_cmd,
    input  [AW-1:0]     uhost_resp_dstaddr,
    input  [DW-1:0]     uhost_resp_data,
    output              uhost_resp_ready
);

    `include "umi_messages.vh"

    localparam DWLOG    = $clog2(DW/8);
    localparam CTRWIDTH = DWLOG + 1;    // width for strobe popcount (0..DW/8)

    // Additional UMI signals
    wire [4:0]      umi_req_cmd_opcode;
    wire [7:0]      umi_req_cmd_len;
    wire [1:0]      umi_req_cmd_prot;
    wire [4:0]      umi_resp_cmd_opcode;
    wire [2:0]      umi_resp_cmd_size;
    wire [7:0]      umi_resp_cmd_len;
    wire            umi_resp_cmd_eom;
    wire [1:0]      umi_resp_cmd_err;

    wire    reset_done;

    la_drsync la_drsync_i (
        .clk     (clk),
        .nreset  (nreset),
        .in      (1'b1),
        .out     (reset_done)
    );

    reg                 write_in_flight;
    reg                 read_in_flight;

    always @(posedge clk or negedge nreset) begin
        if (~nreset)
            write_in_flight <= 1'b0;
        else if (axi_awvalid & axi_awready)
            write_in_flight <= 1'b1;
        else if (axi_bvalid & axi_bready)
            write_in_flight <= 1'b0;
    end

    always @(posedge clk or negedge nreset) begin
        if (~nreset)
            read_in_flight <= 1'b0;
        else if (axi_arvalid & axi_arready)
            read_in_flight <= 1'b1;
        else if (axi_rvalid & axi_rready)
            read_in_flight <= 1'b0;
    end

    // Write Address
    reg  [AW-1:0]       axi_awaddr_r;
    reg  [2:0]          axi_awprot_r;
    reg                 axi_awvalid_r;

    always @(posedge clk or negedge nreset) begin
        if (~nreset) begin
            axi_awaddr_r    <= 'b0;
            axi_awprot_r    <= 'b0;
        end
        else if (axi_awvalid & axi_awready) begin
            axi_awaddr_r    <= axi_awaddr;
            axi_awprot_r    <= axi_awprot;
        end
    end

    always @(posedge clk or negedge nreset) begin
        if (~nreset)
            axi_awvalid_r   <= 1'b0;
        else if (axi_awvalid & axi_awready)
            axi_awvalid_r   <= 1'b1;
        else if (axi_bvalid & axi_bready)
            axi_awvalid_r   <= 1'b0;
    end

    assign axi_awready = !(write_in_flight | read_in_flight) & reset_done;

    // Write data: one UMI write per contiguous run of strobe bits.
    // WDATA lane k is byte (AWADDR aligned down to DW/8) + k, as in
    // AXI. UMI has no byte mask, so the strobe is sent as runs, lowest
    // first; a zero strobe sends nothing.
    integer             i;
    reg                 run_open;
    reg  [DWLOG-1:0]    run_start;
    reg  [CTRWIDTH-1:0] run_len;
    reg  [(DW/8)-1:0]   run_mask;
    reg  [DW-1:0]       axi_wdata_r;
    reg  [(DW/8)-1:0]   wstrb_left;
    reg                 axi_wvalid_r;
    reg                 wait_resp;
    reg  [1:0]          werr;
    wire                write_req_beat;
    wire                write_resp_beat;

    // lowest contiguous run of the strobe bits still to send
    always @* begin
        run_start = {DWLOG{1'b0}};
        for (i = (DW/8)-1; i >= 0; i = i - 1)
            if (wstrb_left[i])
                run_start = i[DWLOG-1:0];
        run_open = 1'b1;
        run_len  = {CTRWIDTH{1'b0}};
        run_mask = {(DW/8){1'b0}};
        for (i = 0; i < (DW/8); i = i + 1)
            if (i >= run_start)
                if (run_open & wstrb_left[i]) begin
                    run_mask[i] = 1'b1;
                    run_len = run_len + 1'b1;
                end
                else
                    run_open = 1'b0;
    end

    always @(posedge clk or negedge nreset) begin
        if (~nreset) begin
            axi_wdata_r     <= 'b0;
            wstrb_left      <= 'b0;
        end
        else if (axi_wvalid & axi_wready) begin
            axi_wdata_r     <= axi_wdata;
            wstrb_left      <= axi_wstrb;
        end
        else if (write_req_beat)
            wstrb_left      <= wstrb_left & ~run_mask;
    end

    always @(posedge clk or negedge nreset) begin
        if (~nreset)
            axi_wvalid_r    <= 1'b0;
        else if (axi_wvalid & axi_wready)
            axi_wvalid_r    <= 1'b1;
        else if (axi_bvalid & axi_bready)
            axi_wvalid_r    <= 1'b0;
    end

    // one UMI write outstanding at a time; B carries the worst error
    always @(posedge clk or negedge nreset) begin
        if (~nreset) begin
            wait_resp       <= 1'b0;
            werr            <= 2'b00;
        end
        else begin
            if (axi_wvalid & axi_wready)
                werr        <= 2'b00;
            else if (write_resp_beat & (umi_resp_cmd_err > werr))
                werr        <= umi_resp_cmd_err;
            if (write_req_beat)
                wait_resp   <= 1'b1;
            else if (write_resp_beat)
                wait_resp   <= 1'b0;
        end
    end

    assign axi_wready  = axi_awvalid_r & !axi_wvalid_r & reset_done;

    // Read address
    reg  [AW-1:0]   axi_araddr_r;
    reg  [2:0]      axi_arprot_r;
    reg             axi_arvalid_r;

    always @(posedge clk or negedge nreset) begin
        if (~nreset) begin
            axi_araddr_r    <= 'b0;
            axi_arprot_r    <= 'b0;
        end
        else if (axi_arvalid & axi_arready) begin
            axi_araddr_r    <= axi_araddr;
            axi_arprot_r    <= axi_arprot;
        end
    end

    always @(posedge clk or negedge nreset) begin
        if (~nreset)
            axi_arvalid_r   <= 1'b0;
        else if (axi_arvalid & axi_arready)
            axi_arvalid_r   <= 1'b1;
        else if (uhost_req_valid & uhost_req_ready & (umi_req_cmd_opcode == UMI_REQ_READ))
            axi_arvalid_r   <= 1'b0;
    end

    assign axi_arready = !(write_in_flight | read_in_flight) & reset_done;

    // UMI request

    assign umi_req_cmd_opcode = write_in_flight ?
                                UMI_REQ_WRITE :
                                UMI_REQ_READ;
    assign umi_req_cmd_len    = write_in_flight ?
                                {{(8-CTRWIDTH){1'b0}}, run_len} - 8'd1 :
                                ((DW/8)-1);
    assign umi_req_cmd_prot   = write_in_flight ?
                                axi_awprot_r[1:0] :
                                axi_arprot_r[1:0];

    umi_pack #(
        .CW                 (CW)
    ) umi_req_pack (
        .cmd_opcode         (umi_req_cmd_opcode),
        .cmd_size           (3'b0),
        .cmd_len            (umi_req_cmd_len),
        .cmd_atype          (8'b0),
        .cmd_prot           (umi_req_cmd_prot),
        .cmd_qos            (4'b0),
        .cmd_eom            (1'b1),
        .cmd_eof            (1'b0),
        .cmd_user           (2'b0),
        .cmd_err            (2'b00),
        .cmd_ex             (1'b0),
        .cmd_hostid         (5'b0),
        .cmd_user_extended  (24'b0),

        .packet_cmd         (uhost_req_cmd)
    );

    wire [23:0] chip_address = {{(24-IDW){1'b0}}, chipid};

    // both directions address the bus aligned word, lanes in place
    assign uhost_req_dstaddr = write_in_flight ?
                               ({axi_awaddr_r[AW-1:DWLOG], {DWLOG{1'b0}}} +
                                {{(AW-DWLOG){1'b0}}, run_start}) :
                               {axi_araddr_r[AW-1:DWLOG], {DWLOG{1'b0}}};
    assign uhost_req_srcaddr = {chip_address, local_routing, 24'b0};
    assign uhost_req_data    = axi_wdata_r >> {run_start, 3'b000};
    assign uhost_req_valid   = write_in_flight ?
                               (axi_awvalid_r & axi_wvalid_r & ~wait_resp &
                                (|wstrb_left) & reset_done) :
                               (axi_arvalid_r & reset_done);

    assign write_req_beat  = write_in_flight & uhost_req_valid &
                             uhost_req_ready;

    // UMI response

    umi_unpack #(
        .CW     (CW)
    ) axilite2umi_resp_unpack (
        // Input CMD
        .packet_cmd         (uhost_resp_cmd),

        // Output Fields
        .cmd_opcode         (umi_resp_cmd_opcode),
        .cmd_size           (umi_resp_cmd_size),
        .cmd_len            (umi_resp_cmd_len),
        .cmd_atype          (),
        .cmd_qos            (),
        .cmd_prot           (),
        .cmd_eom            (umi_resp_cmd_eom),
        .cmd_eof            (),
        .cmd_ex             (),
        .cmd_user           (),
        .cmd_user_extended  (),
        .cmd_err            (umi_resp_cmd_err),
        .cmd_hostid         ()
    );

    assign uhost_resp_ready = write_in_flight ?
                              (wait_resp & reset_done) :
                              (axi_rready & reset_done);

    assign write_resp_beat = write_in_flight & wait_resp &
                             uhost_resp_valid &
                             (umi_resp_cmd_opcode == UMI_RESP_WRITE);

    // Read response
    assign axi_rdata  = uhost_resp_data;
    assign axi_rresp  = umi_resp_cmd_err;
    assign axi_rvalid = read_in_flight &
                        uhost_resp_valid &
                        (umi_resp_cmd_opcode == UMI_RESP_READ) &
                        reset_done;

    // Write response: all runs sent and answered (none for a zero strobe)
    assign axi_bresp  = werr;
    assign axi_bvalid = write_in_flight & axi_awvalid_r & axi_wvalid_r &
                        ~(|wstrb_left) & ~wait_resp & reset_done;

endmodule
