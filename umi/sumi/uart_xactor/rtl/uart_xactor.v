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
 * - UMI to UART transactor, a test model: a UMI device with a transmit
 *   and a receive FIFO in front of an 8N1 UART running at BAUDRATE
 *   from a CLK_FREQ clock.
 *
 * - Register map (byte addresses, read through UMI):
 *   0x0 TX  write: byte to transmit, bits [7:0]
 *   0x4 RX  read: oldest received byte, bits [7:0]
 *   0x8 SR  read: status
 *           [0] rx fifo empty  [1] rx fifo full
 *           [8] tx fifo empty  [9] tx fifo full
 *   Reads of any other address return 0xdeadbeef.
 *
 * - Original design by Edgar E. Iglesias.
 *
 *****************************************************************************/

module uart_xactor
  #(parameter BAUDRATE = 115200,           // uart baud rate
    parameter CLK_FREQ = 100*1000*1000,    // clk frequency (Hz)
    parameter DW = 256,                    // umi data width
    parameter AW = 64,                     // umi address width
    parameter CW = 32                      // umi command width
    )
   (// clock and reset
    input           clk,
    input           nreset,
    // umi device request
    input           udev_req_valid,
    input [CW-1:0]  udev_req_cmd,
    input [AW-1:0]  udev_req_dstaddr,
    input [AW-1:0]  udev_req_srcaddr,
    input [DW-1:0]  udev_req_data,
    output          udev_req_ready,
    // umi device response
    output          udev_resp_valid,
    output [CW-1:0] udev_resp_cmd,
    output [AW-1:0] udev_resp_dstaddr,
    output [DW-1:0] udev_resp_data,
    input           udev_resp_ready,
    // uart pads
    output          tx_pad,
    input           rx_pad
    );

   localparam UART_CLKDIV = (CLK_FREQ / (16 * BAUDRATE) * 16 - 1);
   localparam CDW = $clog2(UART_CLKDIV) + 1;

   localparam REG_TX = 0;
   localparam REG_RX = 4;
   localparam REG_SR = 8;

   localparam STATE_START = 0;
   localparam STATE_STOP = 8;
   localparam STATE_STOP2 = 9;

   // endpoint local interface
   wire [AW-1:0]  loc_addr;
   wire           loc_write;
   wire           loc_read;
   wire [DW-1:0]  loc_wrdata;
   reg [DW-1:0]   loc_rddata;

   // fifos
   wire           rxfifo_full;
   wire           rxfifo_empty;
   wire [7:0]     rxfifo_dout;
   wire           rxfifo_read;
   wire           txfifo_full;
   wire           txfifo_empty;
   wire [7:0]     txfifo_dout;
   wire           txfifo_read;
   wire           txfifo_write;
   wire [31:0]    reg_sr;

   // uart
   reg [CDW-1:0]  clk_i;
   wire           clk_en;
   reg [3:0]      rx_state;
   reg [7:0]      rx_data;
   wire [7:0]     rx_next_data;
   wire           rx_next_data_en;
   reg            reset_sync;
   reg [3:0]      tx_state;
   reg [7:0]      tx_data;
   reg            tx_xmit;
   reg            tx;

   //#####################################
   // UMI endpoint
   //#####################################

   umi_endpoint #(.CW(CW),
                  .AW(AW),
                  .DW(DW))
   ep (// Outputs
       .udev_req_ready    (udev_req_ready),
       .udev_resp_valid   (udev_resp_valid),
       .udev_resp_cmd     (udev_resp_cmd[CW-1:0]),
       .udev_resp_dstaddr (udev_resp_dstaddr[AW-1:0]),
       .udev_resp_data    (udev_resp_data[DW-1:0]),
       .loc_addr          (loc_addr[AW-1:0]),
       .loc_write         (loc_write),
       .loc_read          (loc_read),
       .loc_atomic        (),
       .loc_opcode        (),
       .loc_size          (),
       .loc_len           (),
       .loc_atype         (),
       .loc_wrdata        (loc_wrdata[DW-1:0]),
       // Inputs
       .nreset            (nreset),
       .clk               (clk),
       .udev_req_valid    (udev_req_valid),
       .udev_req_cmd      (udev_req_cmd[CW-1:0]),
       .udev_req_dstaddr  (udev_req_dstaddr[AW-1:0]),
       .udev_req_srcaddr  (udev_req_srcaddr[AW-1:0]),
       .udev_req_data     (udev_req_data[DW-1:0]),
       .udev_resp_ready   (udev_resp_ready),
       .loc_rddata        (loc_rddata[DW-1:0]),
       .loc_ready         (1'b1));

   //#####################################
   // Registers
   //#####################################

   assign reg_sr = {16'b0,
                    6'b0, txfifo_full, txfifo_empty,
                    6'b0, rxfifo_full, rxfifo_empty};

   assign rxfifo_read = loc_read & (loc_addr == REG_RX);
   assign txfifo_write = loc_write & (loc_addr == REG_TX);

   always @(posedge clk or negedge nreset)
     if (!nreset)
       loc_rddata[DW-1:0] <= {DW{1'b0}};
     else if (loc_read)
       case (loc_addr)
         REG_RX  : loc_rddata[DW-1:0] <= {{(DW-8){1'b0}}, rxfifo_dout[7:0]};
         REG_SR  : loc_rddata[DW-1:0] <= {{(DW-32){1'b0}}, reg_sr[31:0]};
         default : loc_rddata[DW-1:0] <= {{(DW-32){1'b0}}, 32'hdeadbeef};
       endcase

   //#####################################
   // FIFOs (80 entries: one line of text)
   //#####################################

   la_syncfifo #(.DW(8),
                 .DEPTH(80),
                 .CTRLW(1),
                 .STATUSW(1))
   rx_fifo (// Outputs
            .wr_full  (rxfifo_full),
            .rd_dout  (rxfifo_dout[7:0]),
            .rd_empty (rxfifo_empty),
            .status   (),
            // Inputs
            .clk      (clk),
            .nreset   (nreset),
            .clear    (1'b0),
            .wr_en    (rx_next_data_en),
            .wr_din   (rx_next_data[7:0]),
            .rd_en    (rxfifo_read),
            .selctrl  (1'b0),
            .ctrl     (1'b0));

   la_syncfifo #(.DW(8),
                 .DEPTH(80),
                 .CTRLW(1),
                 .STATUSW(1))
   tx_fifo (// Outputs
            .wr_full  (txfifo_full),
            .rd_dout  (txfifo_dout[7:0]),
            .rd_empty (txfifo_empty),
            .status   (),
            // Inputs
            .clk      (clk),
            .nreset   (nreset),
            .clear    (1'b0),
            .wr_en    (txfifo_write),
            .wr_din   (loc_wrdata[7:0]),
            .rd_en    (txfifo_read),
            .selctrl  (1'b0),
            .ctrl     (1'b0));

   //#####################################
   // UART bit clock (16x oversampled divider)
   //#####################################

   always @(posedge clk or negedge nreset)
     if (!nreset)
       clk_i[CDW-1:0] <= {CDW{1'b0}};
     else if (clk_i == UART_CLKDIV[CDW-1:0])
       clk_i[CDW-1:0] <= {CDW{1'b0}};
     else
       clk_i[CDW-1:0] <= clk_i[CDW-1:0] + 1'b1;

   assign clk_en = (clk_i == {CDW{1'b0}});

   //#####################################
   // RX
   //#####################################

   assign rx_next_data[7:0] = {rx_pad, rx_data[7:1]};
   assign rx_next_data_en = clk_en & (rx_state == STATE_STOP);

   // reset_sync holds the receiver until the line has been seen idle
   always @(posedge clk or negedge nreset)
     if (!nreset)
       begin
          rx_state[3:0] <= STATE_START;
          rx_data[7:0] <= 8'b0;
          reset_sync <= 1'b1;
       end
     else
       begin
          if (rx_pad)
            reset_sync <= 1'b0;
          if (clk_en)
            if (rx_state == STATE_START)
              begin
                 // wait for the start bit
                 if (!rx_pad & !reset_sync)
                   rx_state[3:0] <= rx_state[3:0] + 1'b1;
              end
            else if (rx_state == STATE_STOP)
              begin
                 rx_state[3:0] <= STATE_START;
                 rx_data[7:0] <= 8'b0;
              end
            else
              begin
                 rx_state[3:0] <= rx_state[3:0] + 1'b1;
                 rx_data[7:0] <= rx_next_data[7:0];
              end
       end

   //#####################################
   // TX
   //#####################################

   assign txfifo_read = ~tx_xmit & ~txfifo_empty;
   assign tx_pad = tx;

   always @(posedge clk or negedge nreset)
     if (!nreset)
       begin
          tx_state[3:0] <= STATE_START;
          tx_data[7:0] <= 8'b0;
          tx_xmit <= 1'b0;
          tx <= 1'b1;
       end
     else
       begin
          if (txfifo_read)
            begin
               tx_xmit <= 1'b1;
               tx_data[7:0] <= txfifo_dout[7:0];
            end
          if (clk_en & tx_xmit)
            if (tx_state == STATE_START)
              begin
                 tx_state[3:0] <= tx_state[3:0] + 1'b1;
                 tx <= 1'b0;
              end
            else if (tx_state == STATE_STOP2)
              begin
                 tx_state[3:0] <= STATE_START;
                 tx_xmit <= 1'b0;
                 tx <= 1'b1;
              end
            else
              begin
                 tx_state[3:0] <= tx_state[3:0] + 1'b1;
                 tx <= tx_data[tx_state[2:0] - 3'd1];
              end
       end

endmodule
