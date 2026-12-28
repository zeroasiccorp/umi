/*******************************************************************************
 * Copyright 2026 Zero ASIC Corporation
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
 *
 * This module converts AXI4 Full read transactions to UMI read requests.
 * An entire AXI read burst is encoded as a single UMI REQ_READ, with
 * ARLEN and ARSIZE mapped directly to cmd_len and cmd_size. The UMI
 * endpoint is responsible for returning one RESP_READ per beat and
 * setting EOM on the last response.
 *
 * Parameters:
 *   CW  - UMI command width (default 32)
 *   DW  - Data width in bits (default 128)
 *   AW  - Address width in bits (default 64)
 *   IDW - AXI ID width (default 8)
 *
 * Config Ports:
 *   hostaddr - UMI source address, used as-is for all read requests.
 *              Typically static; if changed, must be synchronous to clk.
 *
 * Supported AXI4 Features:
 *   - Read address channel (AR) with ID, address, len, size, prot, qos
 *   - Read data channel (R) with ID, data, resp, last
 *   - Variable burst lengths (1-256 beats via ARLEN)
 *   - Variable transfer sizes (via ARSIZE)
 *   - ARPROT[1:0] mapped to UMI PROT field
 *   - ARQOS[3:0] mapped to UMI QOS field
 *   - AXI ID pass-through (ARID -> RID)
 *
 * Unsupported AXI4 Features:
 *   - ARBURST (burst type ignored; address incrementing is delegated to
 *     the UMI endpoint)
 *   - ARLOCK (exclusive/locked access) - signal present but ignored
 *   - ARCACHE (memory attributes) - signal present but ignored
 *   - ARPROT[2] (instruction/data) - only ARPROT[1:0] used
 *   - Multiple outstanding read transactions (ARREADY is low until the
 *     read in flight has returned its last beat)
 *
 * Response Mapping:
 *   - RDATA driven by UMI response data
 *   - RRESP driven by UMI ERR field in the response command
 *   - RLAST driven by UMI EOM bit in the response command
 *   - RID held constant for all beats (latched from ARID on AR handshake)
 *
 * Protocol Notes:
 *   - No FSM; the UMI-RESP-to-R path is combinational
 *   - AR is registered: a UMI device may answer a read before it accepts
 *     the request (umi_endpoint does on a multi-beat read), and AXI
 *     allows no read data before the AR handshake
 *   - Single outstanding read transaction supported
 *   - EOM is always set on the request since the full burst is one UMI
 *     transaction
 *
 ******************************************************************************/

module axird2umi #(
  parameter CW  = 32,
  parameter DW  = 128,
  parameter AW  = 64,
  parameter IDW = 8
)(
  input clk,
  input nreset,

  /* UMI source address for read requests (used as-is, no strobe encoding).
   * Typically static; if changed, must be synchronous to clk. */
  input [AW-1:0] hostaddr,

  //####################################
  // AXI4 FULL Read Channels
  //####################################

  // AXI4 Read Address Channel
  input [IDW-1:0]       s_axi_arid,
  input [AW-1:0]        s_axi_araddr,
  input [7:0]           s_axi_arlen,
  input [2:0]           s_axi_arsize,
  input [1:0]           s_axi_arburst,
  input                 s_axi_arlock,
  input [3:0]           s_axi_arcache,
  input [2:0]           s_axi_arprot,
  input [3:0]           s_axi_arqos,
  input                 s_axi_arvalid,
  output                s_axi_arready,

  // AXI4 Read Data Channel
  output [IDW-1:0]      s_axi_rid,
  output [DW-1:0]       s_axi_rdata,
  output [1:0]          s_axi_rresp,
  output                s_axi_rlast,
  output                s_axi_rvalid,
  input                 s_axi_rready,

  //####################################
  // UMI Host Interface
  //####################################

  // UMI Request Channel
  output                uhost_req_valid,
  output [CW-1:0]       uhost_req_cmd,
  output [AW-1:0]       uhost_req_dstaddr,
  output [AW-1:0]       uhost_req_srcaddr,
  output [DW-1:0]       uhost_req_data,
  input                 uhost_req_ready,

  // UMI Response Channel
  input                 uhost_resp_valid,
  input  [CW-1:0]       uhost_resp_cmd,
  input  [AW-1:0]       uhost_resp_dstaddr,
  input  [DW-1:0]       uhost_resp_data,
  output                uhost_resp_ready
);

  `include "umi_messages.vh"

  localparam STRB_LOG2 = $clog2(DW/8);

  //####################################
  // Registers
  //####################################
  reg           read_in_flight; // AR accepted, last R beat not yet returned
  reg           req_pending;    // UMI request not yet accepted
  reg [IDW-1:0] ar_id;
  reg [AW-1:0]  ar_addr;
  reg [7:0]     ar_len;
  reg [2:0]     ar_size;
  reg [1:0]     ar_prot;
  reg [3:0]     ar_qos;

  //####################################
  // Wires
  //####################################
  wire ar_fire;

  //####################################
  // Helper signals
  //####################################
  assign ar_fire = s_axi_arvalid & s_axi_arready;

  always @(posedge clk)
    if (ar_fire) begin
      ar_id[IDW-1:0]  <= s_axi_arid[IDW-1:0];
      ar_addr[AW-1:0] <= s_axi_araddr[AW-1:0];
      ar_len[7:0]     <= s_axi_arlen[7:0];
      ar_size[2:0]    <= s_axi_arsize[2:0];
      ar_prot[1:0]    <= s_axi_arprot[1:0];
      ar_qos[3:0]     <= s_axi_arqos[3:0];
    end

  // One read at a time: ar_id is the RID of every beat until RLAST
  always @(posedge clk or negedge nreset)
    if (~nreset)
      read_in_flight <= 1'b0;
    else if (ar_fire)
      read_in_flight <= 1'b1;
    else if (s_axi_rvalid & s_axi_rready & s_axi_rlast)
      read_in_flight <= 1'b0;

  always @(posedge clk or negedge nreset)
    if (~nreset)
      req_pending <= 1'b0;
    else if (ar_fire)
      req_pending <= 1'b1;
    else if (uhost_req_ready)
      req_pending <= 1'b0;

  //####################################
  // Data path
  //####################################

  assign s_axi_arready = ~(read_in_flight | req_pending);
  assign uhost_req_valid = req_pending;

  umi_pack #(
    .CW(CW)
  ) u_umi_pack (
    // Command inputs
    .cmd_opcode         (UMI_REQ_READ),
    .cmd_size           (ar_size),
    .cmd_len            (ar_len),
    .cmd_atype          (8'h00),
    .cmd_prot           (ar_prot),
    .cmd_qos            (ar_qos),
    .cmd_eom            (1'b1),
    .cmd_eof            (1'b0),
    .cmd_user           (2'b00),
    .cmd_err            (2'b00),
    .cmd_ex             (1'b0),
    .cmd_hostid         (5'b00000),
    .cmd_user_extended  (24'h00_0000),
    // Output packet
    .packet_cmd         (uhost_req_cmd)
  );

  assign uhost_req_dstaddr = {ar_addr[AW-1:STRB_LOG2], {STRB_LOG2{1'b0}}};
  assign uhost_req_srcaddr = hostaddr;
  assign uhost_req_data = {DW{1'b0}};

  // Connect UMI Response to AXI4 Read Data Channel
  assign s_axi_rvalid         = uhost_resp_valid;
  assign uhost_resp_ready     = s_axi_rready;

  assign s_axi_rid[IDW-1:0]   = ar_id[IDW-1:0];
  assign s_axi_rdata[DW-1:0]  = uhost_resp_data[DW-1:0];
  assign s_axi_rresp[1:0]     = uhost_resp_cmd[UMI_USER_MSB:UMI_USER_LSB];
  assign s_axi_rlast          = uhost_resp_cmd[UMI_EOM_BIT];

endmodule
