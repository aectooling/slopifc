//! Geometry failures preserved through preparation and cached mesh builds.
pub const Error = error{
    OutOfMemory,
    GeometryTooLarge,
    UnsupportedBooleanOperator,
    UnsupportedBooleanOperand,
    InvalidBoolean,
    BooleanCycle,
    BooleanDepthExceeded,
    BooleanOperationFailed,
    IncompleteGeometry,
};

/// Neither resource failures nor a sweep whose stored solid is unsound can turn
/// into a fallback that keeps another part of the item.
pub fn propagateExtrude(err: anyerror) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
    if (err == error.IncompleteGeometry) return error.IncompleteGeometry;
    return propagateResource(err);
}

/// Resource failures cannot turn into successful unsupported-geometry fallbacks.
pub fn propagateResource(err: anyerror) error{ OutOfMemory, GeometryTooLarge }!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MeshTooLarge, error.GeometryTooLarge => return error.GeometryTooLarge,
        else => {},
    }
}
