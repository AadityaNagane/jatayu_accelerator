// Output-stationary processing element.
// Each cycle (when en_i) it multiplies the activation arriving from the west by the
// weight arriving from the north, adds the product into its own accumulator, and
// forwards both operands one register downstream. The product is registered before
// the add, so a multiply and a 32-bit add never share a cycle. The accumulator never
// moves until the tile is finished, so partial sums never cross the array.
module systolic_pe_os #(
    parameter int DW = 8,
    parameter int AW = 32
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 en_i,     // array-wide step enable (stall = freeze)
    input  logic                 clr_i,    // zero the accumulator (start of tile)
    input  logic signed [DW-1:0] a_i,      // from west
    input  logic signed [DW-1:0] b_i,      // from north
    output logic signed [DW-1:0] a_o,      // to east
    output logic signed [DW-1:0] b_o,      // to south
    output logic signed [AW-1:0] acc_o
);
  // Full-width product first: a cast around a_i*b_i would size the multiply at DW bits.
  logic signed [2*DW-1:0] prod, prod_q;
  assign prod = a_i * b_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      a_o    <= '0;
      b_o    <= '0;
      prod_q <= '0;
      acc_o  <= '0;
    end else if (clr_i) begin
      a_o    <= '0;
      b_o    <= '0;
      prod_q <= '0;
      acc_o  <= '0;
    end else if (en_i) begin
      a_o    <= a_i;
      b_o    <= b_i;
      prod_q <= prod;
      acc_o  <= acc_o + AW'(prod_q);
    end
  end
endmodule
