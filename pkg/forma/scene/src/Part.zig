//! 场景里的一个命名零件。引用计数共享：检查点和撤销栈只增加引用，不复制网格。
//! 零件创建后不再修改；改动零件等于用新零件替换。单线程使用。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");

const Allocator = std.mem.Allocator;
const Mesh = forma_mesh.Mesh;
const Part = @This();

/// 零件名，归本零件所有。
name: []const u8,
/// 网格，归本零件所有，只读。
mesh: Mesh,
/// 内部字段：引用数。
refs: u32,

/// 新建引用数为 1 的零件。成功时接管 `mesh`；失败时 `mesh` 仍归调用方。
pub fn create(gpa: Allocator, name: []const u8, mesh: Mesh) Allocator.Error!*Part {
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);
    const p = try gpa.create(Part);
    p.* = .{ .name = owned, .mesh = mesh, .refs = 1 };
    return p;
}

pub fn retain(self: *Part) *Part {
    self.refs += 1;
    return self;
}

/// 减少一个引用，减到 0 时释放。之后调用方不得再用这个指针。
pub fn release(self: *Part, gpa: Allocator) void {
    self.refs -= 1;
    if (self.refs > 0) return;
    self.mesh.deinit(gpa);
    gpa.free(self.name);
    gpa.destroy(self);
}
