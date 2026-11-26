//-----------------------------
// Flex accelerator package
//
// Description:
// Every constant that the RTL and the testbench must agree on lives
// here: bank geometry, PE array shape, GeMV grouping and the address
// map. The testbench packs data with the same constants, so the layout
// is defined in exactly one place.
//
// DESIGN NOTE: memory system
// - 8 banks x 128 bits = 1024 bits (128 B) per cycle in total, the
//   bandwidth limit of the assignment. Bank widths never change; only
//   the role of each bank differs per mode:
//     GeMM: banks 0-1 read A, banks 2-3 read B, banks 4-7 write C
//     GeMV: banks 0-7 read A / x, or write y (whole line)
// - A "line" is the same address in every bank. Byte lane l of a
//   1024-bit line sits in bank l/16, bits [8*(l%16) +: 8].
//-----------------------------
package flex_pkg;

  // Data widths
  localparam int unsigned InDataWidth  = 8;
  localparam int unsigned OutDataWidth = 32;

  // Memory banks
  localparam int unsigned NumBanks     = 8;
  localparam int unsigned BankWidth    = 128;
  localparam int unsigned BankDepth    = 65536;
  localparam int unsigned AddrWidth    = 16;
  localparam int unsigned SizeWidth    = 16;
  localparam int unsigned LineBits     = NumBanks * BankWidth;   // 1024
  localparam int unsigned LanesPerBank = BankWidth / InDataWidth; // 16
  localparam int unsigned WordsPerBank = BankWidth / OutDataWidth;// 4

  // PE array: 16 x 16 PEs, each with 2 multipliers (adder tree)
  localparam int unsigned ArrRows  = 16;
  localparam int unsigned ArrCols  = 16;
  localparam int unsigned PeInputs = 2;

  // GeMV grouping: one group = 4 PE rows = 64 PEs = 128 B of A per cycle
  localparam int unsigned NumGroups  = 4;
  localparam int unsigned GroupRows  = 64;   // y rows per group
  localparam int unsigned BlockRows  = 256;  // y rows per block (all PEs)
  localparam int unsigned ChunkK     = 128;  // x values per x line
  localparam int unsigned ChunkPairs = 64;   // k pairs per x line

  // Address map (GeMV x and y live at the top of the banks)
  localparam logic [AddrWidth-1:0] GemvXBase = 16'hF000;
  localparam logic [AddrWidth-1:0] GemvYBase = 16'hF100;

  // One full line over all banks: line[b] is bank b
  typedef logic [NumBanks-1:0][BankWidth-1:0] line_t;

endpackage
