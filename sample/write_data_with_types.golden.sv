typedef enum logic {
    Op_Read = 1'd0,
    Op_Write = 1'd1
} op_t;

typedef struct packed {
    op_t op;
    logic [7:0] data;
} command_t;

// SPDX-License-Identifier: Apache-2.0

module write_data(
  input command_t cmd,
  output logic [7:0] data
);
  assign data = (cmd.op == Op_Write) ? cmd.data : '0;
endmodule
