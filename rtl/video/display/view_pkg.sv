// Where a scaled picture appears on the screen, and how to step through its source.
package view_pkg;
    typedef struct packed {
        logic [12:0] left;
        logic [11:0] top;
        logic [12:0] width;
        logic [11:0] height;
    } view_t;

    // The same for view_scan.sv. Each output pixel advances the source position by
    // x_step + x_rest / width, each line by y_step + y_rest / height.
    typedef struct packed {
        logic [12:0] left, right;               // right is the first position after the view
        logic [11:0] before_top, last_line;
        logic [2:0] x_step, y_step;             // Down to 1/7 of the source size
        logic [12:0] x_rest, width;
        logic [11:0] y_rest, height;
    } raster_t;
endpackage
