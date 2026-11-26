//-----------------------------
// Flex datapath
//
// Description:
// 16 x 16 array of general_mac_pe (NumInputs = 2, so 512 multipliers),
// the input router that feeds it from the 8 bank read ports, a 128 B
// x register (GeMV), 256 shadow registers (GeMM) and the write mux that
// builds the bank write data.
//
// lane(l) = byte l of the 1024-bit read line (bank l/16, byte l%16).
//
// Input router:
//                 GeMM                          GeMV
//   PE(i,j) a     lanes 2i, 2i+1   (banks 0-1)  lanes 2r, 2r+1, r = 16*(i%4)+j
//   PE(i,j) b     lanes 32+2j, +1  (banks 2-3)  xreg pair x_idx (broadcast)
//   enable        pe_valid                      pe_valid && i/4 == pe_group
//
//   So in GeMM row bus i carries A[16mt+i][2kp +: 2] and column bus j
//   carries B[2kp +: 2][16nt+j]. In GeMV one group of 4 PE rows (64 PEs)
//   takes a full 128 B A line; PE(i,j) owns y[256*blk + 16*i + j].
//
// Write mux:
//   GeMM: banks 4-7 word w (0..15) = shadow[c_row][w]
//   GeMV: banks 0-7 word w (0..31) = acc[2*y_pair + w/16][w%16]
//
// DESIGN NOTE: energy
// Disabled PEs get all-zero operands, so their inputs do not toggle and
// they cost no MAC energy (the PE counts energy on input changes).
//-----------------------------
module flex_datapath
  import flex_pkg::*;
(
  input  logic        clk_i,
  input  logic        rst_ni,
  // Bank read data
  input  line_t       rdata_i,
  // Control from the controller
  input  logic        gemv_i,
  input  logic        pe_valid_i,
  input  logic        pe_init_i,
  input  logic [1:0]  pe_group_i,
  input  logic [5:0]  x_idx_i,
  input  logic        x_load_i,
  input  logic        shadow_capture_i,
  input  logic [3:0]  c_row_i,
  input  logic [2:0]  y_pair_i,
  // Bank write data
  output line_t       wdata_o
);

  // Read line as one flat vector: lane l = rflat[8*l +: 8]
  logic [LineBits-1:0] rflat;
  assign rflat = rdata_i;

  // x register: one 128 B chunk of x
  logic [LineBits-1:0] xreg_q;

  // Accumulators (PE outputs) and shadow registers
  logic signed [OutDataWidth-1:0] acc    [ArrRows][ArrCols];
  logic signed [OutDataWidth-1:0] shadow [ArrRows][ArrCols];

  //---------------------------
  // x register
  //---------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)       xreg_q <= '0;
    else if (x_load_i) xreg_q <= rflat;
  end

  //---------------------------
  // PE array, input router and shadow registers
  //---------------------------
  for (genvar i = 0; i < ArrRows; i++) begin : g_row
    for (genvar j = 0; j < ArrCols; j++) begin : g_col
      // GeMV: row index of this PE inside its group
      localparam int unsigned R = 16 * (i % 4) + j;

      logic                                        en;
      logic signed [PeInputs-1:0][InDataWidth-1:0] a_op;
      logic signed [PeInputs-1:0][InDataWidth-1:0] b_op;
      logic signed [OutDataWidth-1:0]              c;
      logic signed [OutDataWidth-1:0]              sh_q;

      assign en = pe_valid_i && (!gemv_i || (pe_group_i == 2'(i / 4)));

      always_comb begin
        if (!en) begin
          a_op = '0;
          b_op = '0;
        end else if (gemv_i) begin
          a_op = rflat[16*R +: 16];
          b_op = xreg_q[16*x_idx_i +: 16];
        end else begin
          a_op = rflat[16*i +: 16];
          b_op = rflat[256 + 16*j +: 16];
        end
      end

      general_mac_pe #(
        .InDataWidth  ( InDataWidth  ),
        .NumInputs    ( PeInputs     ),
        .OutDataWidth ( OutDataWidth )
      ) i_pe (
        .clk_i        ( clk_i            ),
        .rst_ni       ( rst_ni           ),
        .a_i          ( a_op             ),
        .b_i          ( b_op             ),
        .a_valid_i    ( en               ),
        .b_valid_i    ( en               ),
        .init_save_i  ( pe_init_i && en  ),
        .acc_clr_i    ( 1'b0             ),
        .c_o          ( c                )
      );

      // Shadow: takes the finished tile (value before this clock edge)
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)               sh_q <= '0;
        else if (shadow_capture_i) sh_q <= c;
      end

      assign acc[i][j]    = c;
      assign shadow[i][j] = sh_q;

      // Energy: 1 per 32-bit register update
      always @(sh_q) metrics_pkg::energy += 1;
    end
  end

  //---------------------------
  // Write mux
  //---------------------------
  logic [LineBits-1:0] wflat;

  always_comb begin
    wflat = '0;
    if (gemv_i) begin
      for (int w = 0; w < 32; w++) begin
        wflat[32*w +: 32] = acc[{y_pair_i, 1'b0} + 4'(w / 16)][w % 16];
      end
    end else begin
      for (int w = 0; w < 16; w++) begin
        wflat[512 + 32*w +: 32] = shadow[c_row_i][w];
      end
    end
  end

  assign wdata_o = wflat;

  //---------------------------
  // Area and energy of the registers outside the PEs
  //---------------------------
  // 256 shadows x 1 + x register (1024 bits = 32 x 32-bit) = 288
  initial begin
    #0;
    metrics_pkg::area += ArrRows * ArrCols + LineBits / 32;
    $display("%m added %0d to area", ArrRows * ArrCols + LineBits / 32);
  end

  // x register: 32 words updated per load
  always @(xreg_q) metrics_pkg::energy += LineBits / 32;

endmodule
