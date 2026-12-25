/******************************************************************************
 * Copyright 2024 Zero ASIC Corporation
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
 * - UMI GPIO, a test model: a UMI device that maps byte addresses onto
 *   gpio_out (written) and gpio_in (read).
 *
 * - A write or posted write sets the addressed bytes of gpio_out; a
 *   write is acknowledged with RESP_WR. A read returns the addressed
 *   bytes of gpio_in, split into DW wide RESP_RD packets.
 *
 * - Byte b of a request (b = 0 is the byte at dstaddr) maps to gpio
 *   byte dstaddr[15:0] + b. Bytes beyond the gpio width are ignored on
 *   writes and read as zero.
 *
 * - gpio_out resets to INITVAL.
 *
 *****************************************************************************/

module umi_gpio
  #(parameter DW = 256,          // umi data width
    parameter AW = 64,           // umi address width
    parameter CW = 32,           // umi command width
    parameter IWIDTH = 32,       // gpio_in width
    parameter OWIDTH = 32,       // gpio_out width
    parameter INITVAL = 0        // gpio_out reset value
    )
   (// clock and reset
    input               clk,
    input               nreset,
    // gpio
    input [IWIDTH-1:0]  gpio_in,
    output [OWIDTH-1:0] gpio_out,
    // umi device request
    input               udev_req_valid,
    input [CW-1:0]      udev_req_cmd,
    input [AW-1:0]      udev_req_dstaddr,
    input [AW-1:0]      udev_req_srcaddr,
    input [DW-1:0]      udev_req_data,
    output              udev_req_ready,
    // umi device response
    output              udev_resp_valid,
    output [CW-1:0]     udev_resp_cmd,
    output [AW-1:0]     udev_resp_dstaddr,
    output [DW-1:0]     udev_resp_data,
    input               udev_resp_ready
    );

`include "umi_messages.vh"

   localparam IBYTES = (IWIDTH + 7) / 8;
   localparam OBYTES = (OWIDTH + 7) / 8;

   // request command fields
   wire [4:0]           req_opcode;
   wire [2:0]           req_size;
   wire [7:0]           req_len;
   wire [7:0]           req_atype;
   wire [3:0]           req_qos;
   wire [1:0]           req_prot;
   wire                 req_eof;
   wire                 req_ex;
   wire [1:0]           req_user;
   wire [23:0]          req_user_extended;
   wire [1:0]           req_err;
   wire [4:0]           req_hostid;
   wire                 req_read;
   wire                 req_write;
   wire                 req_posted;
   wire                 req_beat;
   wire                 resp_beat;

   // response command fields
   reg [4:0]            resp_opcode;
   reg [2:0]            resp_size;
   reg [7:0]            resp_len;
   reg [7:0]            resp_atype;
   reg [3:0]            resp_qos;
   reg [1:0]            resp_prot;
   reg                  resp_eom;
   reg                  resp_eof;
   reg                  resp_ex;
   reg [1:0]            resp_user;
   reg [23:0]           resp_user_extended;
   reg [1:0]            resp_err;
   reg [4:0]            resp_hostid;

   // byte padded gpio
   reg [OBYTES*8-1:0]   gpio_out_r;
   wire [IBYTES*8-1:0]  gpio_in_pad;

   // read splitting
   reg                  active;
   reg                  resp_in_progress;
   reg [31:0]           read_bytes_remaining;
   reg [AW-1:0]         read_dstaddr;
   wire [31:0]          nbytes;
   wire [31:0]          flit_bytes;
   wire [31:0]          resp_len_req_next;
   wire [31:0]          resp_len_next;
   wire [31:0]          req_boff;
   wire [31:0]          rd_boff;

   // response packet
   reg                  udev_resp_valid_r;
   reg [AW-1:0]         udev_resp_dstaddr_r;
   reg [DW-1:0]         udev_resp_data_r;

   integer              i;

   //#####################################
   // Request decode
   //#####################################

   umi_unpack #(.CW(CW))
   umi_unpack_i (// Outputs
                 .cmd_opcode        (req_opcode[4:0]),
                 .cmd_size          (req_size[2:0]),
                 .cmd_len           (req_len[7:0]),
                 .cmd_atype         (req_atype[7:0]),
                 .cmd_qos           (req_qos[3:0]),
                 .cmd_prot          (req_prot[1:0]),
                 .cmd_eom           (),
                 .cmd_eof           (req_eof),
                 .cmd_ex            (req_ex),
                 .cmd_user          (req_user[1:0]),
                 .cmd_user_extended (req_user_extended[23:0]),
                 .cmd_err           (req_err[1:0]),
                 .cmd_hostid        (req_hostid[4:0]),
                 // Inputs
                 .packet_cmd        (udev_req_cmd[CW-1:0]));

   assign req_read   = (req_opcode == UMI_REQ_READ);
   assign req_write  = (req_opcode == UMI_REQ_WRITE);
   assign req_posted = (req_opcode == UMI_REQ_POSTED);

   //#####################################
   // Response command
   //#####################################

   umi_pack #(.CW(CW))
   umi_pack_i (// Outputs
               .packet_cmd        (udev_resp_cmd[CW-1:0]),
               // Inputs
               .cmd_opcode        (resp_opcode[4:0]),
               .cmd_size          (resp_size[2:0]),
               .cmd_len           (resp_len[7:0]),
               .cmd_atype         (resp_atype[7:0]),
               .cmd_prot          (resp_prot[1:0]),
               .cmd_qos           (resp_qos[3:0]),
               .cmd_eom           (resp_eom),
               .cmd_eof           (resp_eof),
               .cmd_user          (resp_user[1:0]),
               .cmd_err           (resp_err[1:0]),
               .cmd_ex            (resp_ex),
               .cmd_hostid        (resp_hostid[4:0]),
               .cmd_user_extended (resp_user_extended[23:0]));

   //#####################################
   // Handshakes and read splitting
   //#####################################

   assign udev_req_ready = active &
                           ~((udev_resp_valid & ~udev_resp_ready) |
                             resp_in_progress);

   assign req_beat  = udev_req_valid & udev_req_ready;
   assign resp_beat = udev_resp_valid & udev_resp_ready;

   // bytes still to move, and the bytes in this packet
   assign nbytes = resp_in_progress ?
                   read_bytes_remaining :
                   (({24'd0, req_len} + 32'd1) << req_size);

   assign flit_bytes = (nbytes <= (DW/8)) ? nbytes : (DW/8);

   assign resp_len_req_next = (flit_bytes >> req_size) - 32'd1;
   assign resp_len_next     = (flit_bytes >> resp_size) - 32'd1;

   // gpio byte offset of the request and of the next read packet
   assign req_boff = {16'd0, udev_req_dstaddr[15:0]};
   assign rd_boff  = {16'd0, read_dstaddr[15:0]};

   always @(posedge clk or negedge nreset)
     if (!nreset)
       active <= 1'b0;
     else
       active <= 1'b1;

   //#####################################
   // GPIO and response
   //#####################################

   assign gpio_out = gpio_out_r[OWIDTH-1:0];
   assign gpio_in_pad = {{(IBYTES*8-IWIDTH){1'b0}}, gpio_in};

   assign udev_resp_valid   = udev_resp_valid_r;
   assign udev_resp_dstaddr = udev_resp_dstaddr_r;
   assign udev_resp_data    = udev_resp_data_r;

   always @(posedge clk or negedge nreset)
     if (!nreset)
       begin
          gpio_out_r <= INITVAL;
          read_bytes_remaining <= 32'd0;
          resp_in_progress <= 1'b0;
          read_dstaddr <= {AW{1'b0}};
          udev_resp_valid_r <= 1'b0;
       end
     else if (req_beat)
       begin
          if (req_posted | req_write)
            begin
               for (i = 0; i < DW/8; i = i + 1)
                 if ((i < flit_bytes) &&
                     ((req_boff + i) < OBYTES))
                   gpio_out_r[(req_boff + i)*8 +: 8] <=
                     udev_req_data[i*8 +: 8];
               if (req_write)
                 begin
                    resp_opcode <= UMI_RESP_WRITE;
                    udev_resp_valid_r <= 1'b1;
                 end
            end
          else if (req_read)
            begin
               for (i = 0; i < DW/8; i = i + 1)
                 udev_resp_data_r[i*8 +: 8] <=
                   ((i < flit_bytes) &&
                    ((req_boff + i) < IBYTES)) ?
                   gpio_in_pad[(req_boff + i)*8 +: 8] :
                   8'b0;
               resp_opcode <= UMI_RESP_READ;
               udev_resp_valid_r <= 1'b1;
               if (nbytes > (DW/8))
                 begin
                    resp_in_progress <= 1'b1;
                    read_bytes_remaining <= nbytes - flit_bytes;
                    read_dstaddr <= udev_req_dstaddr +
                                    {{(AW-32){1'b0}}, flit_bytes};
                 end
            end
          // fields copied from the request
          resp_size <= req_size;
          resp_len <= resp_len_req_next[7:0];
          resp_atype <= req_atype;
          resp_prot <= req_prot;
          resp_qos <= req_qos;
          resp_eom <= (nbytes <= (DW/8));
          resp_eof <= req_eof;
          resp_user <= req_user;
          resp_err <= req_err;
          resp_ex <= req_ex;
          resp_hostid <= req_hostid;
          resp_user_extended <= req_user_extended;
          udev_resp_dstaddr_r <= udev_req_srcaddr;
       end
     else if (resp_beat)
       if (resp_in_progress)
         if (read_bytes_remaining == 32'd0)
           begin
              udev_resp_valid_r <= 1'b0;
              resp_in_progress <= 1'b0;
           end
         else
           begin
              read_bytes_remaining <= read_bytes_remaining - flit_bytes;
              resp_len <= resp_len_next[7:0];
              // the packet just sent was full: it had a successor
              udev_resp_dstaddr_r <= udev_resp_dstaddr + (DW/8);
              read_dstaddr <= read_dstaddr + {{(AW-32){1'b0}}, flit_bytes};
              resp_eom <= (read_bytes_remaining <= (DW/8));
              for (i = 0; i < DW/8; i = i + 1)
                udev_resp_data_r[i*8 +: 8] <=
                  ((i < flit_bytes) &&
                   ((rd_boff + i) < IBYTES)) ?
                  gpio_in_pad[(rd_boff + i)*8 +: 8] :
                  8'b0;
           end
       else
         udev_resp_valid_r <= 1'b0;

endmodule
