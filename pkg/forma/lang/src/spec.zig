const std = @import("std");
const Dialect = @import("root.zig").Dialect;

pub fn get(dialect: Dialect, topic: ?[]const u8, gbnf: bool) ?[]const u8 {
    if (topic) |raw| {
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(name, "pipe")) return pipe;
        if (std.ascii.eqlIgnoreCase(name, "compact")) return compact;
        if (std.ascii.eqlIgnoreCase(name, "deform")) return "solidify(t,offset=-1,open_top=false); deform(\"bend\"|\"twist\"|\"taper\",axis=z,angle=45,factor=0.5,subdivs=0); deform(\"curve\",path=[(x,y,z),...],axis=z); deform(\"lattice\",corners=[8 points]).";
        if (std.ascii.eqlIgnoreCase(name, "curves")) return "bezier(points,segs=24) and nurbs(points,degree=3,segs=32,weights=) return 3D paths. extrude2d(outer,z0,z1,holes=); sweep(profile,path,scale_end=1,twist=0,closed=false).";
        if (std.ascii.eqlIgnoreCase(name, "uv") or std.ascii.eqlIgnoreCase(name, "normals")) return "smooth(angle=35,weighted=true); flat(); unwrap(angle=45,margin=0.01); decimate(ratio=0.5,faces=).";
        if (std.ascii.eqlIgnoreCase(name, "remesh")) return "remesh(voxel_size=0.08); bisect(normal=(0,0,1),offset=0,clear_inner=false,cap=true); load(\"mesh.glb\") loads GLB, OBJ or STL when the host supplies the asset.";
        if (std.ascii.eqlIgnoreCase(name, "scene")) return "Export all named parts as separate glTF nodes with MCP export(scene=true) or CLI --scene --out scene.glb.";
        return null;
    }
    if (gbnf) return grammar;
    return switch (dialect) {
        .pipe => pipe,
        .compact => compact,
    };
}

const pipe =
    \\Forma-Pipe (Z up, meters): name = primitive(...) | op(...). Continue a line with leading '|'.
    \\Primitives: box(sx,sy,sz), cyl(r,h,segs=32,axis=z), cone(r0,r1,h), sphere(r), torus(R,r), pipe(ro,ri,h), thread(r_minor,r_major,pitch,turns), loft(sections), revolve(profile), tube(path,r), arc_tube, sweep, extrude2d, text3d, load.
    \\Place with at=(x,y,z) or a list of points, rot=(rx,ry,rz) in degrees, or z0=bottom.
    \\Ops: add(other,at=), cut(other,at=), intersect(other), bevel(edges,width,segs=1), shell(t,open_top=true), extrude(faces,dist), inset(faces,amt,depth=0), subsurf, solidify, mirror, array, radial.
    \\Transforms: move(x,y,z), rot(rx,ry,rz), scale(sx,sy,sz), align(axis,min|center|max,value), on(base), align_z0(z). Appearance: mat, color, smooth, flat, unwrap.
    \\Query with section(part,z) or clearance(a,b). Scripts are transactional. Use inspect with topic deform, curves, uv, remesh or scene for more.
    \\
;

const compact =
    \\Forma-DSL (Z up, meters, one statement per line):
    \\new NAME PRIMITIVE, or PRIMITIVE NAME ARGS
    \\Primitives: box sx sy sz; cyl r h [segs] [axis]; cone r0 r1 h [segs] [axis]; sph r; tor R r;
    \\rev segs r0,z0 r1,z1 ...; arc cx cy cz rx rz a0 a1 r [segs]; tube r x,y,z ...; ext2 z0 z1 x,y ...
    \\Placement: @ x y z | z0 z | ax x/y/z | rot rx ry rz
    \\Ops: add/sub/int TARGET OPERAND; bev NAME edges width [segs]; shl NAME thickness [open/closed];
    \\ext NAME faces distance; ins NAME faces amount [depth]; subdiv NAME levels; mov/rot/scl NAME x y z;
    \\z0 NAME z; mir NAME axis; del NAME; ckpt TAG; rb TAG; undo.
    \\
;

const grammar =
    \\root ::= ws sep* (stmt (sep+ stmt)* sep*)?
    \\stmt ::= (ident ws "=" ws)? expr
    \\expr ::= sum (nlws "|" ws ident ws call)*
    \\sum ::= product (ws [+-] ws product)*
    \\product ::= unary (ws [*/] ws unary)*
    \\unary ::= ([+-] ws)* atom
    \\atom ::= number | string | ident (ws call)? | call | list
    \\call ::= "(" nlws (arg (nlws "," nlws arg)* (nlws ",")?)? nlws ")"
    \\arg ::= (ident ws "=" ws)? expr
    \\list ::= "[" nlws (expr (nlws "," nlws expr)* (nlws ",")?)? nlws "]"
    \\ident ::= [a-zA-Z_] [a-zA-Z0-9_]*
    \\number ::= ([0-9]+ ("." [0-9]*)? | "." [0-9]+) ([eE] [+-]? [0-9]+)?
    \\string ::= "\"" [^"\n]* "\"" | "'" [^'\n]* "'"
    \\sep ::= ws (";" | "\n" | "#" [^\n]* "\n") ws
    \\ws ::= [ \t\r]*
    \\nlws ::= [ \t\r\n]*
    \\
;
