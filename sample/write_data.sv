// SPDX-License-Identifier: Apache-2.0

module write_data(
  input command_t cmd,
  output logic [7:0] data
);
  assign data = (cmd.op == Op_Write) ? cmd.data : '0;
endmodule
