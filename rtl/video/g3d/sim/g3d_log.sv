// Writes what passes between the core's stages to the file +log=name, in the
// same form as the model (Model::log): planes, quads behind the depth test
// and pixels in front of the blender. The first line that differs shows
// which stage went wrong.
module g3d_log (
    input wire clk, reset,
    input wire plane_we_a, plane_we_b,
    input wire [3:0] plane_pair,
    input wire g3d_pkg::plane_t plane_a, plane_b,
    input wire quad_go,
    input wire g3d_pkg::quad_t quad,
    input wire combine,
    input wire g3d_pkg::cquad_t side_quad,
    input wire [1:0] side_tex,
    input wire [3:0][7:0][7:0] side_color,
    input wire [1:0][3:0][31:0] texel,
    input wire [1:0][7:0] factor,
    input wire pixel_go,
    input wire g3d_pkg::pixel_t pixel
);
    int planes, quads, texels, pixels;
    string name;
    initial if ($value$plusargs("log=%s", name)) begin
        planes = $fopen({name, ".planes"}, "w");
        quads = $fopen({name, ".quads"}, "w");
        texels = $fopen({name, ".texels"}, "w");
        pixels = $fopen({name, ".pixels"}, "w");
    end
    final if (planes != 0) begin
        $fclose(planes); $fclose(quads); $fclose(texels); $fclose(pixels);
    end
    always @(posedge clk) if (planes != 0 && !reset) begin
        if (plane_we_a) $fwrite(planes, "%0d a %09x %09x %09x\n", plane_pair, plane_a.base, plane_a.dx, plane_a.dy);
        if (plane_we_b) $fwrite(planes, "%0d b %09x %09x %09x\n", plane_pair, plane_b.base, plane_b.dx, plane_b.dy);
        if (quad_go && quad.cov != 0) $fwrite(quads, "%0d %0d %x\n", {quad.qx, 1'b0}, {quad.qy, 1'b0}, quad.cov);
        if (combine && side_quad.q.cov != 0) begin
            $fwrite(texels, "%0d %0d %x", {side_quad.q.qx, 1'b0}, {side_quad.q.qy, 1'b0}, side_quad.q.cov);
            for (int k = 0; k < 2; k++) if (side_tex[k]) begin
                for (int i = 0; i < 4; i++) if (side_quad.q.cov[i]) $fwrite(texels, " %08x", texel[k][i]);
                $fwrite(texels, " %02x", factor[k]);
            end
            for (int i = 0; i < 4; i++) if (side_quad.q.cov[i]) $fwrite(texels, " %016x", side_color[i]);
            $fwrite(texels, "\n");
        end
        if (pixel_go && pixel.c.q.cov != 0) begin
            $fwrite(pixels, "%0d %0d %x", {pixel.c.q.qx, 1'b0}, {pixel.c.q.qy, 1'b0}, pixel.c.q.cov);
            for (int i = 0; i < 4; i++) if (pixel.c.q.cov[i]) $fwrite(pixels, " %08x", pixel.argb[i]);
            $fwrite(pixels, "\n");
        end
    end
endmodule
bind g3d g3d_log log_i (
    .clk, .reset, .plane_we_a, .plane_we_b, .plane_pair, .plane_a, .plane_b, .quad_go(quad_valid && quad_ready), .quad,
    .combine, .side_quad, .side_tex, .side_color, .texel, .factor(tex_factor), .pixel_go(pixel_valid && pixel_ready), .pixel
);
