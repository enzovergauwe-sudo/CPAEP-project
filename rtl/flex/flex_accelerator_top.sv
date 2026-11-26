//-----------------------------
// Flex accelerator top
//
// Description:
// Controller + datapath. The 8 SRAM banks (single_port_memory,
// DataWidth 128) sit outside, in the testbench, like in the baseline.
// N == 1 runs GeMV, anything else runs GeMM.
//
// Bandwidth: 8 banks x 128 bits = 1024 bits per cycle in total, and
// each bank does at most one read or one write per cycle.
//-----------------------------
module flex_accelerator_top
  import flex_pkg::*;
(
  input  logic                               clk_i,
  input  logic                               rst_ni,
  input  logic                               start_i,
  input  logic [SizeWidth-1:0]               M_size_i,
  input  logic [SizeWidth-1:0]               K_size_i,
  input  logic [SizeWidth-1:0]               N_size_i,
  // SRAM banks
  output logic [NumBanks-1:0][AddrWidth-1:0] bank_addr_o,
  output logic [NumBanks-1:0]                bank_re_o,
  output logic [NumBanks-1:0]                bank_we_o,
  output line_t                              bank_wdata_o,
  input  line_t                              bank_rdata_i,
  // Status
  output logic                               done_o
);

  logic       gemv;
  logic       pe_valid;
  logic       pe_init;
  logic [1:0] pe_group;
  logic [5:0] x_idx;
  logic       x_load;
  logic       shadow_capture;
  logic [3:0] c_row;
  logic [2:0] y_pair;

  flex_controller i_controller (
    .clk_i            ( clk_i          ),
    .rst_ni           ( rst_ni         ),
    .start_i          ( start_i        ),
    .M_size_i         ( M_size_i       ),
    .K_size_i         ( K_size_i       ),
    .N_size_i         ( N_size_i       ),
    .bank_addr_o      ( bank_addr_o    ),
    .bank_re_o        ( bank_re_o      ),
    .bank_we_o        ( bank_we_o      ),
    .gemv_o           ( gemv           ),
    .pe_valid_o       ( pe_valid       ),
    .pe_init_o        ( pe_init        ),
    .pe_group_o       ( pe_group       ),
    .x_idx_o          ( x_idx          ),
    .x_load_o         ( x_load         ),
    .shadow_capture_o ( shadow_capture ),
    .c_row_o          ( c_row          ),
    .y_pair_o         ( y_pair         ),
    .busy_o           ( /* unused */   ),
    .done_o           ( done_o         )
  );

  flex_datapath i_datapath (
    .clk_i            ( clk_i          ),
    .rst_ni           ( rst_ni         ),
    .rdata_i          ( bank_rdata_i   ),
    .gemv_i           ( gemv           ),
    .pe_valid_i       ( pe_valid       ),
    .pe_init_i        ( pe_init        ),
    .pe_group_i       ( pe_group       ),
    .x_idx_i          ( x_idx          ),
    .x_load_i         ( x_load         ),
    .shadow_capture_i ( shadow_capture ),
    .c_row_i          ( c_row          ),
    .y_pair_i         ( y_pair         ),
    .wdata_o          ( bank_wdata_o   )
  );

endmodule
