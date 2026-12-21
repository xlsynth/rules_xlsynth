typedef enum logic {
    Op_Read = 1'd0,
    Op_Write = 1'd1
} op_t;

typedef struct packed {
    op_t op;
    logic [7:0] data;
} command_t;

