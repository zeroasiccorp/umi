// axird2umi wired straight to umi_endpoint. The device behind the endpoint
// has no memory: every 32-bit word reads back as its own address.
module tb_axird2umi_endpoint
  #(parameter DW = 128,
    parameter CW = 32,
    parameter AW = 64,
    parameter IDW = 8
    )
   (input             clk,
    input             nreset,
    // AXI4 read address channel
    input [IDW-1:0]   s_axi_arid,
    input [AW-1:0]    s_axi_araddr,
    input [7:0]       s_axi_arlen,
    input [2:0]       s_axi_arsize,
    input [1:0]       s_axi_arburst,
    input             s_axi_arlock,
    input [3:0]       s_axi_arcache,
    input [2:0]       s_axi_arprot,
    input [3:0]       s_axi_arqos,
    input             s_axi_arvalid,
    output            s_axi_arready,
    // AXI4 read data channel
    output [IDW-1:0]  s_axi_rid,
    output [DW-1:0]   s_axi_rdata,
    output [1:0]      s_axi_rresp,
    output            s_axi_rlast,
    output            s_axi_rvalid,
    input             s_axi_rready
    );

   wire          req_valid;
   wire [CW-1:0] req_cmd;
   wire [AW-1:0] req_dstaddr;
   wire [AW-1:0] req_srcaddr;
   wire [DW-1:0] req_data;
   wire          req_ready;
   wire          resp_valid;
   wire [CW-1:0] resp_cmd;
   wire [AW-1:0] resp_dstaddr;
   wire [DW-1:0] resp_data;
   wire          resp_ready;
   wire          loc_read;
   wire [AW-1:0] loc_addr;
   reg [DW-1:0]  loc_rddata;

   axird2umi #(.CW(CW),
               .DW(DW),
               .AW(AW),
               .IDW(IDW))
   axird2umi_i (.clk                (clk),
                .nreset             (nreset),
                .hostaddr           ({AW{1'b0}}),
                .s_axi_arid         (s_axi_arid),
                .s_axi_araddr       (s_axi_araddr),
                .s_axi_arlen        (s_axi_arlen),
                .s_axi_arsize       (s_axi_arsize),
                .s_axi_arburst      (s_axi_arburst),
                .s_axi_arlock       (s_axi_arlock),
                .s_axi_arcache      (s_axi_arcache),
                .s_axi_arprot       (s_axi_arprot),
                .s_axi_arqos        (s_axi_arqos),
                .s_axi_arvalid      (s_axi_arvalid),
                .s_axi_arready      (s_axi_arready),
                .s_axi_rid          (s_axi_rid),
                .s_axi_rdata        (s_axi_rdata),
                .s_axi_rresp        (s_axi_rresp),
                .s_axi_rlast        (s_axi_rlast),
                .s_axi_rvalid       (s_axi_rvalid),
                .s_axi_rready       (s_axi_rready),
                .uhost_req_valid    (req_valid),
                .uhost_req_cmd      (req_cmd),
                .uhost_req_dstaddr  (req_dstaddr),
                .uhost_req_srcaddr  (req_srcaddr),
                .uhost_req_data     (req_data),
                .uhost_req_ready    (req_ready),
                .uhost_resp_valid   (resp_valid),
                .uhost_resp_cmd     (resp_cmd),
                .uhost_resp_dstaddr (resp_dstaddr),
                .uhost_resp_data    (resp_data),
                .uhost_resp_ready   (resp_ready));

   umi_endpoint #(.CW(CW),
                  .AW(AW),
                  .DW(DW))
   umi_endpoint_i (.clk               (clk),
                   .nreset            (nreset),
                   .udev_req_valid    (req_valid),
                   .udev_req_cmd      (req_cmd),
                   .udev_req_dstaddr  (req_dstaddr),
                   .udev_req_srcaddr  (req_srcaddr),
                   .udev_req_data     (req_data),
                   .udev_req_ready    (req_ready),
                   .udev_resp_valid   (resp_valid),
                   .udev_resp_cmd     (resp_cmd),
                   .udev_resp_dstaddr (resp_dstaddr),
                   .udev_resp_data    (resp_data),
                   .udev_resp_ready   (resp_ready),
                   .loc_addr          (loc_addr),
                   .loc_write         (),
                   .loc_read          (loc_read),
                   .loc_atomic        (),
                   .loc_opcode        (),
                   .loc_size          (),
                   .loc_len           (),
                   .loc_atype         (),
                   .loc_wrdata        (),
                   .loc_rddata        (loc_rddata),
                   .loc_ready         (1'b1));

   integer i;
   always @(posedge clk)
     if (loc_read)
       for (i = 0; i < DW/32; i = i + 1)
         loc_rddata[32*i+:32] <= loc_addr[31:0] + 4*i;

endmodule
