// SPDX-License-Identifier: Apache-2.0

`include "command_pkg.sv"

module write_data(
  input command_t cmd,
  output logic [7:0] data
);
  assign data = (cmd.op == Op_Write) ? cmd.data : '0;
endmodule
