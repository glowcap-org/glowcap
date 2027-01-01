//! Reflected optional Loam ABI header. Prose owns the crossing contracts.
const std = @import("std");
const abi = @import("c_abi_loam");
const header_emit = @import("header_emit.zig");

fn n(comptime value: comptime_int) []const u8 {
    return std.fmt.comptimePrint("{d}", .{value});
}
const Output = @import("output").Output;
pub const step_name = "gen-header-loam";
pub const outputs = [_]Output{.{ .path = "include/glowcap_loam.h", .generate = generate }};
const names = [_][]const u8{
    "glowcap_loam_call_disclose_reads_copying",
    "glowcap_loam_read_scope_size_bound",
    "glowcap_loam_call_reserve_continuation_copying",
    "glowcap_loam_continuation_reservation_source",
    "glowcap_loam_continuation_reservation_target",
    "glowcap_loam_pending_continuation_take",
    "glowcap_loam_pending_continuation_absent",
    "glowcap_loam_pending_continuation_release",
    "glowcap_loam_continuation_release",
    "glowcap_loam_continuation_project",
    "glowcap_loam_continuation_project_reads_copying",
    "glowcap_loam_continuation_execute_copying",
    "glowcap_loam_effect_execution_result",
    "glowcap_loam_effect_execution_release",
    "glowcap_loam_continuation_size_bound",
    "glowcap_loam_effect_execution_result_size_bound",
    "glowcap_loam_validate_configuration",
    "glowcap_loam_schema_size_bound",
    "glowcap_loam_reference_call_size_bound",
    "glowcap_loam_reference_uri_call_size_bound",
    "glowcap_loam_graph_call_size_bound",
    "glowcap_loam_invocation_call_size_bound",
    "glowcap_loam_forwarding_size_bound",
    "glowcap_loam_content_staging_size_bound",
    "glowcap_loam_reference_staging_size_bound",
    "glowcap_loam_metadata_claim",
    "glowcap_loam_store_plan",
    "glowcap_loam_store_finish",
    "glowcap_loam_store_collect_plan",
    "glowcap_loam_store_record_bytes",
    "glowcap_loam_collect_after",
    "glowcap_loam_collect_stop",
    "glowcap_loam_store_collecting",
    "glowcap_loam_store_size",
    "glowcap_loam_store_least_capacity",
    "glowcap_loam_store_report_size",
    "glowcap_loam_store_measure_needed",
    "glowcap_loam_work_kind",
    "glowcap_loam_work_plan",
    "glowcap_loam_work_finish",
    "glowcap_loam_restore_plan",

    "glowcap_loam_clear_last_error",
    "glowcap_loam_work_report_unstarted",
    "glowcap_loam_policy_value",
    "glowcap_loam_policy_value_for_kind",
    "glowcap_loam_has_pending_work",
    "glowcap_loam_work_report_unknown",
    "glowcap_loam_store_new",
    "glowcap_loam_store_new_in",
    "glowcap_loam_store_release",
    "glowcap_loam_attach",
    "glowcap_loam_attachment_release",
    "glowcap_loam_advance",
    "glowcap_loam_next_work",
    "glowcap_loam_work_complete",
    "glowcap_loam_work_release",
    "glowcap_loam_call_reply",
    "glowcap_loam_call_replace_copying",
    "glowcap_loam_call_replace_graph_copying",
    "glowcap_loam_call_page_reference",
    "glowcap_loam_call_source",
    "glowcap_loam_call_accounting_path",
    "glowcap_loam_call_refuse_copying",
    "glowcap_loam_call_retain_prepared_reference",
    "glowcap_loam_call_disclose_page",
    "glowcap_loam_references_restore_page",
    "glowcap_loam_references_restore_page_with_uri",
    "glowcap_loam_references_inspect_page_uri",
    "glowcap_loam_call_page_saved_uri",
    "glowcap_loam_call_disclose",
    "glowcap_loam_references_restore",
    "glowcap_loam_references_save_copying",
    "glowcap_loam_references_save_live",
    "glowcap_loam_references_save_live_dependent",
    "glowcap_loam_call_prepared_live_dependent",
    "glowcap_loam_call_matches_live_dependent",
    "glowcap_loam_call_facet_exporter",
    "glowcap_loam_live_start",
    "glowcap_loam_live_marker",
    "glowcap_loam_live_generation",
    "glowcap_loam_call_append_reference",
    "glowcap_loam_call_append_reference_keeping",
    "glowcap_loam_call_replace_reference",
    "glowcap_loam_call_remove_reference",
    "glowcap_loam_last_error",
    "glowcap_loam_resource_stage",
    "glowcap_loam_store_abort",
    "glowcap_loam_archive_fingerprint",
};
const Spec = struct {
    pub const c = @import("c_abi_loam");
    pub const emitted_fns = &names;
    pub fn special(comptime T: type) ?[]const u8 {
        if (T == abi.GlowcapLoamRequirementFn or T == ?abi.GlowcapLoamRequirementFn) return "GlowcapLoamRequirementFn";
        if (T == abi.GlowcapLoamInvokeFn or T == ?abi.GlowcapLoamInvokeFn) return "GlowcapLoamInvokeFn";
        if (T == abi.GlowcapLoamForwardFn or T == ?abi.GlowcapLoamForwardFn) return "GlowcapLoamForwardFn";
        if (T == abi.GlowcapLoamReferencesFn or T == ?abi.GlowcapLoamReferencesFn) return "GlowcapLoamReferencesFn";
        if (T == abi.GlowcapLoamEntropyFn or T == ?abi.GlowcapLoamEntropyFn) return "GlowcapLoamEntropyFn";
        if (T == abi.GlowcapLoamKvFn or T == ?abi.GlowcapLoamKvFn) return "GlowcapLoamKvFn";
        return null;
    }
};
const E = header_emit.Emit(Spec);
const limit_consts = [_][]const u8{
    "GLOWCAP_LOAM_METADATA_SIZE",
    "GLOWCAP_LOAM_MAX_KEY_BYTES",
    "GLOWCAP_LOAM_MAX_URI_BYTES",
    "GLOWCAP_LOAM_MAX_DELEGATION_DEPTH",
};
const identity_consts = [_][]const u8{"GLOWCAP_LOAM_ARCHIVE_FINGERPRINT"};
const emitted_consts = limit_consts ++ identity_consts ++ abi.error_code_names;
comptime {
    E.guardFns("c_abi_loam", "glowcap_loam_");
    E.guardConsts("glowcap_loam.h", "add it to `limit_consts` or `identity_consts` in tools/gen/header/loam.zig, or an error code to `error_code_names` in src/c_abi/loam/mod.zig", &emitted_consts, &.{}, .{});
}
fn generate(gpa: std.mem.Allocator) ![]u8 {
    var b: header_emit.Buf = .empty;
    errdefer b.deinit(gpa);
    try b.appendSlice(gpa,
        \\/* GENERATED by zig build gen-header-loam. Do not edit. */
        \\#ifndef GLOWCAP_LOAM_H
        \\#define GLOWCAP_LOAM_H
        \\#include "glowcap_host.h"
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
    );
    try b.appendSlice(gpa, "typedef struct GlowcapLoamStore GlowcapLoamStore;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamAttachment GlowcapLoamAttachment;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamCall GlowcapLoamCall;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamContinuationReservation GlowcapLoamContinuationReservation;\ntypedef struct GlowcapLoamPendingContinuation GlowcapLoamPendingContinuation;\ntypedef struct GlowcapLoamContinuation GlowcapLoamContinuation;\ntypedef struct GlowcapLoamEffectExecution GlowcapLoamEffectExecution;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamReferences GlowcapLoamReferences;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamPageHandle GlowcapLoamPageHandle;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamWork GlowcapLoamWork;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamInvocation GlowcapLoamInvocation;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamRequirement GlowcapLoamRequirement;\n");
    try b.appendSlice(gpa, "typedef struct GlowcapLoamGraphSchema GlowcapLoamGraphSchema;\n");
    try b.appendSlice(gpa, "typedef int32_t (*GlowcapLoamRequirementFn)(void *, const GlowcapLoamInvocation *, GlowcapLoamRequirement *);\n");
    try b.appendSlice(gpa, "typedef int32_t (*GlowcapLoamInvokeFn)(void *, GlowcapLoamCall *, const GlowcapLoamInvocation *);\n");
    try b.appendSlice(gpa, "/* Borrowed selector, actual target method and payload byte count. No argument projection. */\n");
    try b.appendSlice(gpa, "typedef int32_t (*GlowcapLoamForwardFn)(void *, GlowcapLoamCall *, const uint8_t *, size_t, const uint8_t *, size_t, size_t);\n");
    try b.appendSlice(gpa, "typedef int32_t (*GlowcapLoamReferencesFn)(void *, GlowcapLoamReferences *, const GlowcapLoamInvocation *);\n");
    try b.appendSlice(gpa, "typedef int32_t (*GlowcapLoamEntropyFn)(void *, uint8_t *, size_t);\n");
    try E.emitStruct(&b, gpa, abi.GlowcapLoamObject, "GlowcapLoamObject", &@as([@typeInfo(abi.GlowcapLoamObject).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamSchema, "GlowcapLoamSchema", &@as([@typeInfo(abi.GlowcapLoamSchema).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamValueBounds, "GlowcapLoamValueBounds", &.{ "All value nodes, including roots and struct values.", "Struct keys, counted separately from their values.", "Total copied leaves, keys, tags, digits and error text.", "Capability occurrences, including repeated identities." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamContinuationBounds, "GlowcapLoamContinuationBounds", &.{ "Shared immutable custody contribution to continuation_bytes.", "Independent C observer metadata, held until Pending or Continuation releases.", "Temporary target decoding contribution to the source call_bytes." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamEffectExecutionBounds, "GlowcapLoamEffectExecutionBounds", &.{ "Owning result, C observer and bounded projection storage. Constructor input spines are separate.", "Shared Host dispatch metadata; queue, actors and registry have separate owners." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamEffectResult, "GlowcapLoamEffectResult", &.{ "Zero pending, one ready, two unsent, three unknown.", "Failure provenance, reason and context for unsent/unknown, and zero fields otherwise.", "Failure return code for unsent/unknown; zero otherwise.", "Ready value: spines borrow until next result query; leaves until execution release. Each query grants independent capability occurrences.", "Failure text borrows execution.", "Failure text bytes." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamInvocationBounds, "GlowcapLoamInvocationBounds", &.{ "Complete inbound vector, including mutate sequence/method wrappers.", "Fresh and persisted receipt results for this profile's lifetime.", "Retained incoming verb bytes.", "Application custody acquisitions, including repeated fields.", "Zero or one: include mutation receipt creation and replay.", "Zero or one: include a local dependent target." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamStagingBounds, "GlowcapLoamStagingBounds", &.{ "Unique staged rows in one transaction.", "Retained complete encoded proposals, excluding temporary encoding and backend metadata.", "Largest contributing complete encoded record." });
    const limit_docs = comptime blk: {
        const fields = @typeInfo(abi.GlowcapLoamLimits).@"struct".field_names;
        var docs: [fields.len][]const u8 = @splat("");
        for (fields, 0..) |field, index| {
            if (std.mem.eql(u8, field, "read_ahead")) docs[index] = "Records a walk may read before it needs them, each holding a cache slot until demand pins it; zero reads nothing ahead.";
            if (std.mem.eql(u8, field, "max_references")) docs[index] = "Live attachment endpoints, independent of Store retention tokens.";
            if (std.mem.eql(u8, field, "max_retentions")) docs[index] = "Live Store roots, including restored recipes held through settlement.";
            if (std.mem.eql(u8, field, "max_continuations")) docs[index] = "Live receipt continuations, independent of pending call admission; zero disables reservations.";
            if (std.mem.eql(u8, field, "continuation_bytes")) docs[index] = "Complete immutable intent and exact-target custody per continuation. Host actors, registry and application executor buffers have separate owners.";
            if (std.mem.eql(u8, field, "max_continuation_targets")) docs[index] = "Exact target occurrences per continuation, including repeated identities.";
            if (std.mem.eql(u8, field, "forward_reply_bytes")) docs[index] = "Fixed owning reply allowance per forwarded target execution; must be nonzero and fit its owning Call.";
        }
        break :blk docs;
    };
    try E.emitStruct(&b, gpa, abi.GlowcapLoamLimits, "GlowcapLoamLimits", &limit_docs);
    try E.emitStruct(&b, gpa, abi.GlowcapLoamBound, "GlowcapLoamBound", &@as([@typeInfo(abi.GlowcapLoamBound).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamConstraint, "GlowcapLoamConstraint", &@as([@typeInfo(abi.GlowcapLoamConstraint).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamKindRule, "GlowcapLoamKindRule", &@as([@typeInfo(abi.GlowcapLoamKindRule).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamPolicy, "GlowcapLoamPolicy", &@as([@typeInfo(abi.GlowcapLoamPolicy).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitBareStruct(&b, gpa, abi.GlowcapLoamRequirement, "GlowcapLoamRequirement", &@as([@typeInfo(abi.GlowcapLoamRequirement).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamResourceId, "GlowcapLoamResourceId", &.{ "Authority domain, in big-endian byte order.", "Resource slot within that domain.", "Exact slot incarnation." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamBoundResource, "GlowcapLoamBoundResource", &.{ "Descriptive canonical identity, never authority.", "Current resource kind.", "Canonical resource row in the Store.", "Owner resource-graph revision, not grant admission." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamGraphVerb, "GlowcapLoamGraphVerb", &.{ "Registered source method whose forwarded requirement reads current scalar graph pages. Attachment creation copies at most " ++ n(abi.prose_limits.max_graph_verbs) ++ " nonempty names, each at most " ++ n(abi.prose_limits.max_graph_verb_bytes) ++ " bytes; callbacks borrow pages and restore no fields.", "Method name bytes." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamGraph, "GlowcapLoamGraph", &.{ "Allowed graph page schemas; copied at attachment creation.", "Schema count.", "Maximum pages excluding the root.", "Maximum aggregate payload bytes including the root.", "Maximum graph edges.", "Original source methods requiring current graph pages before forwarding admission. Undeclared methods prepare no graph on forwarding. Names must be unique and registered in the method table.", "Declared source method count; at most 128. Zero permits a null pointer." });
    inline for (.{ "GlowcapLoamGraphSchema", "GlowcapLoamPage", "GlowcapLoamGraphField", "GlowcapLoamPageReplacement" }) |name| {
        const Type = @field(abi, name);
        try E.emitStruct(&b, gpa, Type, name, &@as([@typeInfo(Type).@"struct".field_names.len][]const u8, @splat("")));
    }
    try E.emitBareStruct(&b, gpa, abi.GlowcapLoamInvocation, "GlowcapLoamInvocation", &@as([@typeInfo(abi.GlowcapLoamInvocation).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamMethod, "GlowcapLoamMethod", &@as([@typeInfo(abi.GlowcapLoamMethod).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamReadMethod, "GlowcapLoamReadMethod", &.{ "Trusted read verb.", "Verb bytes.", "Interface index for each returned capability in depth-first Value traversal order.", "Exact capability occurrence count; zero forbids capability results." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamReadInterface, "GlowcapLoamReadInterface", &.{ "Allowed read methods; effect methods require receipt execution.", "Method count." });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamContent, "GlowcapLoamContent", &.{ "", "", "", "Declared methods, copied at attach.", "Method count: at least one and at most " ++ n(abi.prose_limits.max_content_methods) ++ ". More refuses the attach as an invalid argument before anything is copied.", "", "", "", "", "", "" });
    try E.emitStruct(&b, gpa, abi.GlowcapLoamResource, "GlowcapLoamResource", &@as([@typeInfo(abi.GlowcapLoamResource).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamPolicyValue, "GlowcapLoamPolicyValue", &@as([@typeInfo(abi.GlowcapLoamPolicyValue).@"struct".field_names.len][]const u8, @splat("")));
    try E.emitStruct(&b, gpa, abi.GlowcapLoamBytes, "GlowcapLoamBytes", &.{ "Inputs are consumed synchronously; callback output lasts until the next callback.", "Byte count.", "Zero means absent; one means present, including an empty value." });
    try b.appendSlice(gpa, "typedef int32_t (*GlowcapLoamKvFn)(void *, uint32_t, const uint8_t *, size_t, const GlowcapLoamBytes *, GlowcapLoamBytes *);\n");
    try E.emitConsts(&b, gpa, &limit_consts);
    try E.emitConsts(&b, gpa, &identity_consts);
    try E.emitFn(&b, gpa, "glowcap_loam_store_new", &.{ "metadata", "metadata_len", "schemas", "schema_count", "limits", "out_store" }, "Construct a portable Store from exclusively claimed encoded metadata. Schema descriptors are copied. Inputs borrow for this call; out_store owns one release. No backend is opened.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_new_in", &.{ "context", "metadata", "metadata_len", "schemas", "schema_count", "limits", "out_store" }, "Construct a portable Store using the Context allocator for every Store and attachment allocation. The Context and its allocator callbacks outlive the Store and all its borrows. Metadata and schema rules match store_new.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_release", &.{"raw"}, "Release a standalone Store. Backend-owned Stores release through their backend owner. Busy leaves the handle alive while attachments, workers, transactions, or leases survive.");
    try E.emitFn(&b, gpa, "glowcap_loam_attach", &.{ "raw", "host_handle", "contents", "content_count", "entropy", "ctx", "out_attachment" }, "Attach copied content declarations to an existing Host and Store. Contexts borrow until successful attachment release. Callbacks run synchronously on the Host thread and cannot unwind or reenter driving verbs. Entropy fills fresh unpredictable bytes across restarts.");
    try E.emitFn(&b, gpa, "glowcap_loam_attachment_release", &.{"raw"}, "Release a quiescent attachment. Busy preserves the attachment, its Host borrow, contexts, and outstanding work. Held Host capabilities remain releasable and reject later calls.");
    try E.emitFn(&b, gpa, "glowcap_loam_advance", &.{ "raw", "out_progress" }, "Advance shared preparation and installation on the Host thread, outside callbacks. This performs no storage I/O.");
    try E.emitFn(&b, gpa, "glowcap_loam_next_work", &.{ "raw", "recovery", "out_work" }, "Take one submitted storage effect. The returned work owns immutable borrowed batch/read storage until its worker retires. An uncertain batch automatically selects recovery after the original worker has completed and been released; recovery=1 explicitly requires that state. WOULD_BLOCK means every slot is taken, or the engine has no reader free and no write waits, so complete a work first. Complete and release each work exactly once.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_complete", &.{ "raw", "out_completed" }, "After joining the storage worker, install its result on the Host thread. out_completed reports whether the handle is completed, including refusal after consumption. A reentrant call or unfinished worker leaves it uncompleted and owned. Repeated completion is stale. Unknown writes retain their recovery barrier.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_release", &.{"raw"}, "Release a completed work handle. Busy refuses an unretired worker. Null succeeds. Releasing a live worker is never cancellation.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_reply", &.{ "call", "value" }, "Copy a passable reply into the retained call arena during a callback. A second reply refuses. Capability disclosure is checked by the shared managed service before settlement.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_replace_copying", &.{ "call", "bytes", "len" }, "Copy a replacement payload into the retained call arena. The shared transaction persists it with the admitted operation. Inputs borrow for this call.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_replace_graph_copying", &.{ "call", "payload", "payload_len", "pages", "count" }, "Copy a complete owned-page candidate. A keep token borrows this preparation: null payload preserves the page, non-null payload updates its bytes while preserving exact fields; schema, version and fields must be zero. New pages carry exact held fields. Root binding, pages, recipes and managed receipt commit together as one content effect. No provisional capability escapes. A write field with null page captures reference (index must be zero); a non-null page copies that prepared page capability field (reference must be zero). Index zero excludes the resource binding. Retained fields preserve exact recipe edges without restoring their targets. Foreign tokens, invalid indices and weak fields refuse before capture.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_page_reference", &.{ "call", "page", "index", "out_reference" }, "Borrow a prepared page's exact saved field through callback return. Indices omit its protected resource binding. This does not authorize reply disclosure or retain authority after settlement.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_source", &.{ "call", "out_reference" }, "Return one owned occurrence of the actual invoking endpoint for comparison with saved receipt custody. This declares no reply disclosure. Release it through glowcap_host_ref_release.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_accounting_path", &.{ "call", "out_path", "capacity", "out_count" }, "Copy admitted source grant record names into caller storage, nearest first. The validated working set supplies the ancestors. At most " ++ n(abi.prose_limits.max_accounting_path) ++ " records; insufficient capacity refuses without writing a prefix. These are accounting data and confer no authority. Valid only during the callback.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_refuse_copying", &.{ "call", "reason", "len" }, "Copy an application refusal into the retained bounded arena. The explanation must be nonempty UTF-8 and at most " ++ n(abi.prose_limits.max_refusal_bytes) ++ " bytes. A second refusal or a reply refuses. Return an application failure from the callback; this setter stages no mutation and grants no retry authority.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_retain_prepared_reference", &.{ "call", "reference", "out_reference" }, "Own one occurrence of exact prepared reference custody beyond callback return. Preparation validates its recipe; this grants no disclosure. Release the returned occurrence through glowcap_host_ref_release. Output zeroes on refusal.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_disclose_reads_copying", &.{ "call", "target", "interfaces", "interface_count", "role", "out_reference" }, "Read callback only: copy the original admitted source intent and declared recursive read interfaces. Return a callback-borrowed declared facade over the exact target; current source and upstream admission govern each later call. Returned capabilities are recursively mediated; wrong counts and undeclared verbs refuse. A bounded weak cache preserves exact target/interface identity while facets survive. The facade owns no durable recipe and refuses after its actual source lifetime ends. Output zeroes on refusal; no raw target is disclosed.");
    try E.emitFn(&b, gpa, "glowcap_loam_read_scope_size_bound", &.{ "arguments", "source_verb_bytes", "interfaces", "methods", "verb_bytes", "result_roles", "targets", "out_bytes" }, "Derive the shared physical continuation_bytes allowance for one read scope, copied source intent, interface declarations and weak target cache. Counts cover all methods and result occurrences; verb_bytes sums declared method names. targets matches max_continuation_targets. Host actors/registry and temporary C/Rust declaration projection are separately owned.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_disclose_page", &.{ "call", "page", "index", "dependent", "out_value" }, "Declare exact or dependent page-field authority in the reply. Tokens belong to this preparation. Shared disclosure and commit confirmation govern settlement.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_restore_page", &.{ "references", "page", "index" }, "Declare restoration of a prepared page field before invocation. Token selection cannot address arbitrary object names; field indices omit the resource binding.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_restore_page_with_uri", &.{ "references", "page", "index" }, "Declare exact page restoration and retain its canonical foreign URI through callback return. Local recipes return null metadata; live recipes have no durable URI. This opt-in copy uses the retained Call budget and releases recipe residency before restoring the next field.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_inspect_page_uri", &.{ "references", "page", "index" }, "Inspect a prepared field's canonical recipe without restoring authority or dialing its exporter. Retained URI bytes use the same bounded Call allowance as restore_page_with_uri. Local and live recipes return null metadata, including expired live custody. Inspection grants no capability disclosure.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_page_saved_uri", &.{ "call", "page", "index", "out_uri", "out_len" }, "Borrow a prepared field's canonical foreign URI through callback return. Requires explicit restore_page_with_uri or inspect_page_uri declaration. Local and live recipes return null/zero. Metadata grants no capability disclosure.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_disclose", &.{ "call", "index", "dependent", "out_value" }, "Declare a strong saved application field in the current reply. Application indices omit the protected resource binding. dependent=1 returns a facet mediated by both the invoking grant and saved authority. The returned value borrows the call arena.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_restore", &.{ "raw", "index" }, "Declare a stored field for restoration after current grant admission. The token borrows only through the reference callback. Duplicate or absent fields refuse.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_save_copying", &.{ "raw", "reference", "uri", "uri_len" }, "Declare exact held authority for saving. Local targets need no URI. A foreign target needs an established sturdy URI verified through Host before content staging. URI bytes copy before return; declarations are bounded.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_save_live", &.{ "raw", "reference" }, "Declare exact held authority for Host-lifetime storage. Shared preparation reserves bounded actual capability custody before waits. Live startup must confirm before admission. Storage contains a recipe and lifetime marker, never the runtime handle; restart refuses old live fields.");
    try E.emitFn(&b, gpa, "glowcap_loam_references_save_live_dependent", &.{ "raw", "source", "target" }, "Declare a live dependent facet from an actual managed source and exact target. Preparation constructs and reserves the facet before waits. Its calls check both authorities; its recipe contains no runtime handles.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_prepared_live_dependent", &.{ "call", "source", "target", "out_reference" }, "Borrow only the facet from this callback's matching prepared declaration. The borrow ends with the callback. Obtaining it grants no reply disclosure.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_matches_live_dependent", &.{ "call", "facet", "source", "target", "out_matches" }, "Compare a committed live facet's actual guarded pair for exact settlement retry. Returns zero on mismatch; constructs and discloses no authority.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_facet_exporter", &.{ "call", "facet", "out_session" }, "Borrow the Host-owned exporter behind a facet this attachment made: a read facade it disclosed, or a committed live dependent facet. Null means no exporter. No target capability is disclosed and no retain is created. Do not release the session handle; its lifetime belongs to the existing Host session.");
    try E.emitFn(&b, gpa, "glowcap_loam_live_start", &.{ "raw", "prior", "capacity" }, "Reserve the bounded live-reference inventory and initiate a new lifetime through this attachment's existing work lane. Null prior creates a marker; a non-null prior is trusted stored startup metadata and advances its checked current row. Drive advance, work and recovery until live_marker succeeds. Repeated start refuses. No live authority is admitted before exact commit confirmation.");
    try E.emitFn(&b, gpa, "glowcap_loam_live_generation", &.{ "raw", "out_generation" }, "Return the confirmed generation of this live marker. The generation advances on each Host restart; the marker name remains stable. Pending and failed startup zero output. Together marker and generation identify an incarnation but confer no invocation or restoration authority.");
    try E.emitFn(&b, gpa, "glowcap_loam_live_marker", &.{ "raw", "out_marker" }, "Return the confirmed lifetime's descriptive marker name. WouldBlock keeps output zero until startup's storage work and recovery retire. Failure also zeroes output. Persist the name with trusted startup metadata; it carries no invocation or restoration authority.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_append_reference", &.{ "call", "reference" }, "Append a strong saved field after surviving committed fields. Foreign targets need declared preparation. Payload and fields share one transaction; no authority escapes before confirmed commit.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_append_reference_keeping", &.{ "call", "reference", "keep" }, "Append a strong saved field and keep at most keep fields, dropping the oldest in the same commit. A content that is a log declares its length here and writes no trimming. A dropped field is removed as glowcap_loam_call_remove_reference removes one. keep of zero is refused with nothing recorded. On a store that refuses adds, an append that drops as many fields as it adds still commits when it leaves the store no more bytes.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_replace_reference", &.{ "call", "index", "reference" }, "Replace a committed strong field with exact held authority. Indices name the committed list throughout invocation; duplicate edits refuse. Foreign targets need declared preparation.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_remove_reference", &.{ "call", "index" }, "Remove a committed strong field without revoking its target or publication. Indices name the committed list throughout invocation. Payload and removals commit together.");
    try E.emitFn(&b, gpa, "glowcap_loam_last_error", &.{ "buf", "len" }, "Read the immediate thread-local Loam error. Text is diagnostic; return codes own branching." ++ header_emit.last_error_copy_doc);
    try E.emitFn(&b, gpa, "glowcap_loam_resource_stage", &.{ "raw", "policy", "owner_id", "kind", "schema", "version", "payload", "payload_len", "delegation_depth", "out_resource" }, "Privileged creation stages a fresh owner, root resource, grant, content, and use/control endpoints atomically. The first content edge strongly retains its resource and is excluded from application field indices. Owner identity is fresh namespace data, not authority. Output names remain provisional until commit. Failure aborts staging; no capability escapes.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_abort", &.{"raw"}, "Abort unsubmitted staging before any backend write. Refuses an attached Store or an in-flight write. An LMDB companion commit consumes its transaction through the shared completion contract.");
    try E.emitFn(&b, gpa, "glowcap_loam_archive_fingerprint", &.{}, "Return this archive's reflected callable and layout fingerprint before the first ordinary call.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_report_unknown", &.{"raw"}, "After joining the original write worker, report an indeterminate commit. Complete and release this work before taking recovery. Other effect kinds refuse.");
    try E.emitConsts(&b, gpa, &abi.error_code_names);
    try E.emitFn(&b, gpa, "glowcap_loam_has_pending_work", &.{ "raw", "out_pending" }, "Observe pending shared work on the Host thread. A parked effect is pending without necessarily being runnable; advance reports actual transitions.");
    try E.emitFn(&b, gpa, "glowcap_loam_policy_value", &.{ "policy", "requirement", "out_value" }, "Validate a bounded descriptor and construct policy terms from declared keys and bounds. Inputs borrow for this call; the shared Zig policy algebra produces the allocation-free output.");
    try E.emitFn(&b, gpa, "glowcap_loam_policy_value_for_kind", &.{ "policy", "kind", "requirement", "out_value" }, "Construct terms supported by one declared exact interface. Kind is schema data; this check supplies no authority or reusable admission for an effect.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_report_unstarted", &.{"raw"}, "After proving a submitted executor job never ran, report failure without inventing a commit. A write completes unchanged; an unstarted recovery leaves the existing indeterminate barrier intact. Complete and release the work on the Host thread.");
    try E.emitFn(&b, gpa, "glowcap_loam_clear_last_error", &.{}, "Clear this archive's thread-local diagnostic slot.");
    try E.emitFn(&b, gpa, "glowcap_loam_metadata_claim", &.{ "identity", "create", "previous", "previous_len", "out_metadata", "out_len" }, "Compute a fresh exclusive claim. create=0 requires existing metadata, create=1 requires absence, and create=2 atomically initializes absence or opens the exact persisted identity. Only previous=NULL with previous_len=0 represents absence; a present empty row is corrupt. The adapter atomically persists the GLOWCAP_LOAM_METADATA_SIZE output under its exclusive lock before exposing a constructed Store. Existing data never resets or changes identity.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_plan", &.{ "raw", "recovery", "callback", "context" }, "Evaluate startup commit or recovery in the adapter atomic transaction. KV operations 0=get, 1=put, 2=remove, 3=next consume borrows synchronously; returned rows remain valid until the next callback. Only get and next may return WOULD_BLOCK for an unloaded row; OK with present=0 means absence. Preserve emitted writes in the same transaction across resumption. Other failures require abort and terminal finish. Callbacks cannot reenter or retire this Loam owner. No installation is implied. WOULD_BLOCK with a collection batch open means finish that batch first.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_collect_plan", &.{ "raw", "work_limit", "callback", "context" }, "Evaluate one bounded collection batch of at most work_limit steps, plus the steps that finish its open unit, in the adapter atomic transaction. KV rules match store_plan, and operation 3=next returns the first key under the prefix key that is strictly after the floor input, with present=0 for none, in output memory that lasts until the next callback. A get of that key must return that row until the next write. Finish with glowcap_loam_store_finish(raw, 0, outcome). Refused while an attachment exists or a creation is staged, and WOULD_BLOCK with a startup batch open means finish that batch first.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_record_bytes", &.{ "raw", "out_bytes" }, "Read committed record bytes without I/O. Excludes indexes, collection work and engine pages.");
    try E.emitFn(&b, gpa, "glowcap_loam_collect_after", &.{ "raw", "baseline_bytes", "growth_bytes", "work_limit" }, "Collect after growth_bytes of committed record growth above baseline_bytes or the last completed cycle, and when a write is refused for room. Use zero to count existing records. The baseline cannot exceed current record bytes. Growth and work limits must be positive. Advance emits bounded write work through the ordinary worker. A step refused for room is retried at half the size and reports nothing. The smallest reports its cause and waits for a commit, a successful engine resize or a storage report that gives collection more room. A step refused for another cause reports it and waits for a commit or a write refused for room. One attachment of a Store schedules at a time, and a second refuses Busy.");
    try E.emitFn(&b, gpa, "glowcap_loam_collect_stop", &.{"raw"}, "Stop the collection collect_after scheduled. A batch already emitted finishes, and no further one is emitted. An unfinished cycle restarts from the current holders under the next collector. A stop made while the Store has a write in flight finishes on this attachment's next advance, which has_pending_work reports. After that, collect_after may schedule again. Stopping an attachment that schedules none succeeds.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_collecting", &.{ "raw", "out_collecting" }, "On the Store owner thread or while the Store is idle, report 1 for a collection in progress and 0 otherwise.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_size", &.{ "raw", "out_used", "out_soft", "out_limit", "out_refused" }, "Read the latest committed or reported size without I/O. Call on the Store owner thread or while the Store is idle. *out_used is the bytes the engine measured, *out_soft the size from which a write that adds data is refused with GLOWCAP_LOAM_ERR_FULL, and *out_limit the size nothing passes. All three are zero until the first measurement or report since opening, or when there is no size limit. *out_refused counts the writes refused for room since the store opened. A store at or past *out_soft still reads, deletes, revokes and collects, and a collection or a delete is what gives it room.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_measure_needed", &.{ "raw", "refused", "out_needed" }, "After a write retires, read whether supplied storage should be measured again. Pass refused=1 if that write was refused for room, otherwise 0. *out_needed is 1 after a refusal, at the soft limit, or when counted usage has moved a sixty-fourth of capacity from the last accepted report_size. Otherwise it is 0. Before the first report only a refusal requests measurement. The query performs no I/O. A refusal applies to this write only. Counted changes remain due until a report succeeds or usage returns below the thresholds. A refused report preserves the previous measurement baseline. Invalid refused values return GLOWCAP_ERR_INVALID_ARGUMENT. An engine-owned store refuses this query. Refusal zeroes the output.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_least_capacity", &.{ "raw", "out_bytes" }, "Read the smallest max_bytes glowcap_loam_store_report_size can take now. It keeps the limits apart and covers any space a collection has borrowed, even if the store holds more. A planned write returns GLOWCAP_ERR_WOULD_BLOCK until it settles or recovers. For a store opened by an engine companion, use that engine's least_capacity instead.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_report_size", &.{ "raw", "used_bytes", "max_bytes", "quota_bytes" }, "Report used_bytes and set the store limit to max_bytes. If the storage has a separate quota, pass it in quota_bytes. It must cover max_bytes. Pass zero to use max_bytes as the quota. More free space under the quota can restart a blocked collection even when the store limit stays the same. From then on the store counts the bytes each write puts, refuses a write that adds data with GLOWCAP_LOAM_ERR_FULL before the storage runs out, and keeps room for the deletes, revokes and collection that free it, as an engine does. The plan of a refused write returns that code and its transaction must abort. glowcap_loam_store_size reads the result at once. The count credits no byte a write removes, so report again after work that frees and whenever the storage's own figures move. A store that holds more than max_bytes allows takes the limit and refuses adds until it has freed enough. A max_bytes too small to keep its limits apart, or any figure above a quarter of the 64-bit range, returns GLOWCAP_ERR_INVALID_ARGUMENT, and one that leaves a running collection less room than it has borrowed returns GLOWCAP_ERR_WOULD_BLOCK until its cycle ends. A planned write also returns GLOWCAP_ERR_WOULD_BLOCK until it settles or recovers. A store an engine companion opened keeps its engine's account and refuses this. It does no I/O.");
    try E.emitFn(&b, gpa, "glowcap_loam_store_finish", &.{ "raw", "recovery", "outcome" }, "After the startup transaction retires, report 0=completed plan, 1=known abort, 2=indeterminate write, 3=a write the database aborted for lack of room, returned like a known abort. Recovery admits only 0 and 1, refuses indeterminate or aborted outcomes and preserves its barrier. Only successful installation permits exposing provisional resource names.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_kind", &.{ "raw", "out_kind" }, "Report 0=read, 1=write, 2=name lookup, 3=recovery. Only writes need a readwrite transaction; recovery observes committed metadata.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_plan", &.{ "raw", "callback", "context" }, "Evaluate a submitted effect through transaction-local KV callbacks. Returned rows remain valid until the next callback; put/remove synchronously consume key/value bytes. Only get and next may return WOULD_BLOCK, preserving emitted writes in the same transaction. Other failures require abort and terminal finish. Callbacks cannot reenter or retire this Loam owner. Successful evaluation retains a plan until the terminal event; it does not install or retire work.");
    try E.emitFn(&b, gpa, "glowcap_loam_work_finish", &.{ "raw", "outcome" }, "After physical database retirement, report 0=completed plan, 1=known abort, 2=indeterminate write, 3=a write the database aborted for lack of room, which settles as StorageCapacity. Then complete and release work on the Host thread. Only writes admit outcomes 2 and 3. Duplicate retirement refuses.");
    try E.emitFn(&b, gpa, "glowcap_loam_restore_plan", &.{ "raw", "object", "callback", "context", "out_ref" }, "Restore a rooted endpoint from adapter-owned transaction-local rows. WOULD_BLOCK means a row is missing, or the resident cache has no free slot until a lease or a read in flight is released. Any call while one of the Store's commits is in flight returns GLOWCAP_LOAM_ERR_STALE_COMPLETION. Retry after that work completes. The adapter retains the returned Host occurrence until the read transaction terminates and releases it on abort. Trusted persisted names never bypass endpoint validation.");
    try E.emitFn(&b, gpa, "glowcap_loam_validate_configuration", &.{ "schemas", "schema_count", "limits" }, "Validate copied schema descriptors and bounded Store configuration without opening or claiming physical storage.");
    try E.emitFn(&b, gpa, "glowcap_loam_call_reserve_continuation_copying", &.{ "call", "targets", "target_count", "out_reservation", "out_pending" }, "Receipt callback only: copy original intent and retain exact source/target custody before staging its durable effect record. Reservation borrows only through callback return; Pending owns an independent observer and must be taken or released. Confirmed commit activates custody, unknown commit keeps it reserved, absence cancels it. No foreign activation callback or executor admission occurs at confirmation. Refusal leaves both outputs null and no observer ownership escapes.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_reservation_source", &.{ "reservation", "out_reference" }, "During the receipt callback, acquire one independent retain of the actual invoking source. Release this occurrence through Host ref_release after copying or staging it. Refusal zeroes output.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_reservation_target", &.{ "reservation", "index", "out_reference" }, "During the receipt callback, acquire one independent retain of the exact selected target occurrence. No descriptor lookup or substitute target. Release through Host ref_release; refusal zeroes output.");
    try E.emitFn(&b, gpa, "glowcap_loam_pending_continuation_take", &.{ "pending", "out_continuation" }, "Top-level synchronous poll. WouldBlock preserves unconfirmed Pending; Unchanged preserves canceled Pending until release. Success consumes Pending and transfers the identical preallocated observer as an owned Continuation. It performs no work or allocation. Refusal leaves output null.");
    try E.emitFn(&b, gpa, "glowcap_loam_pending_continuation_absent", &.{ "pending", "out_absent" }, "Report 1 once the commit is confirmed absent and 0 while it is pending or confirmed. Read-only and valid during content callbacks, where take refuses. A taken observer refuses with WrongPhase.");
    try E.emitFn(&b, gpa, "glowcap_loam_pending_continuation_release", &.{"pending"}, "Observer release, null-safe and valid during content callbacks. Does not cancel an uncertain storage outcome. Kernel confirmation retains its own custody until confirmed activation or absence; inert observer metadata and attachment borrow end only on final release.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_release", &.{"continuation"}, "Consuming release, null-safe and valid during content callbacks. Independent endpoints and admitted executions retain their own custody.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_project", &.{ "continuation", "index", "out_reference" }, "Create one independently owned public dispatch handle for the exact target. Each invocation rechecks original source intent and current target admission; public completion rechecks source after waits. Release its occurrence through Host ref_release. Refusal zeroes output.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_project_reads_copying", &.{ "continuation", "index", "interfaces", "interface_count", "role", "out_reference" }, "Copy declared read interfaces over an exact activated target. The read scope retains immutable continuation custody without copying source intent or arguments. Every invocation and recursive result rechecks original admission. The independently owned facade survives release of the executor observer; release through Host ref_release. Undeclared methods and capability results refuse. Output zeroes on refusal.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_execute_copying", &.{ "continuation", "index", "verb", "verb_len", "args", "args_len", "reply_bytes", "out_execution" }, "Top-level private receipt execution through original source and exact target admission. Copies input into the existing owning Host queue before return; borrows no callback or wire Session. Fixed reply and C projection storage are independently bounded. Execution independently borrows the attachment until release; Continuation may release immediately. Refusal leaves output null and admits no target effect.");
    try E.emitFn(&b, gpa, "glowcap_loam_effect_execution_result", &.{ "execution", "out_result" }, "Top-level synchronous observation, no driving or redispatch. Ready preserves exact completed custody despite later source pause/revoke. Unsent proves no target admission; unknown requires application receipt recovery. Spines expire at next result query, leaves and failure text at execution release. Every successful ready query grants independent exact capability occurrences; release each through Host ref_release. Projection refusal zeroes output, rolls back new grants and preserves ready for retry without changing execution outcome.");
    try E.emitFn(&b, gpa, "glowcap_loam_effect_execution_release", &.{"execution"}, "Top-level consuming observer release, null-safe. WouldBlock during a content callback preserves the complete owner for a later boundary. Detaches observation without undoing an admitted effect. Result borrows expire; independently projected capability occurrences remain owned by their consumers.");
    try E.emitFn(&b, gpa, "glowcap_loam_continuation_size_bound", &.{ "arguments", "verb_bytes", "targets", "out_bounds" }, "Derive shared continuation custody, independent C observer metadata and source-call target decoding contributions. Pure scalar query; does not admit work. Host actors/registry and application executor buffers are separate. Refusal zeroes every output.");
    try E.emitFn(&b, gpa, "glowcap_loam_effect_execution_result_size_bound", &.{ "reply_bytes", "out_bounds" }, "Derive complete caller result/observer/projection allowance and separate Host dispatch metadata from fixed reply_bytes. Temporary C input conversion, queue, endpoint actors and registry are separate owners. No allocation or admission. Refusal zeroes every output.");
    try E.emitFn(&b, gpa, "glowcap_loam_schema_size_bound", &.{ "raw", "out_bytes" }, "Derive the maximum encoded record bytes for this schema, including envelope and checksum, from the shared writer. No allocation, payload scan or storage access. Sizing does not admit a schema or guarantee backend capacity. Overflow refuses and leaves output zero.");
    try E.emitFn(&b, gpa, "glowcap_loam_content_staging_size_bound", &.{ "resource_path", "receipt", "out_bounds" }, "Derive retained encoded proposals for one managed content effect: target and ancestors, owner, change batch and history, plus optional mutation receipt and invoking endpoint. resource_path includes the target and must fit the managed path limit; receipt is zero or one. Add application root/pages and fresh reference recipes separately. Creation, resource/control edits, multiple effects, temporary encoding and backend metadata are separate. No allocation, reads or admission. Refusal zeroes every output field.");
    try E.emitFn(&b, gpa, "glowcap_loam_reference_staging_size_bound", &.{ "saves", "out_bounds" }, "Derive retained encoded proposals for at most one canonical local/foreign recipe per fresh save. Reused committed fields need no new row. Add application and managed participants separately. Zero saves produces zero demand. Temporary encoding and backend metadata are separate. No allocation, reads or admission. Overflow zeroes every output field.");
    try E.emitFn(&b, gpa, "glowcap_loam_reference_uri_call_size_bound", &.{ "count", "uri_bytes", "out_bytes" }, "Derive extra Call bytes for explicitly requested restoration URI copies, including allocation overhead. Add normal reference preparation separately. No allocation or I/O; overflow or excessive URI size refuses with zero output.");
    try E.emitFn(&b, gpa, "glowcap_loam_reference_call_size_bound", &.{ "restores", "saves", "uri_bytes", "out_bytes" }, "Derive a conservative reference contribution to call_bytes for one declared preparation and staging attempt, including C request spines, supplied URI copies, shared save/restore state, recipe payloads and one temporary parser window. Counts bound every declared occurrence, not distinct targets. uri_bytes bounds supplied and stored input lengths; canonical expansion is included, up to GLOWCAP_LOAM_MAX_URI_BYTES. Block headers, alignment and growth slack are included. Add invocation projections, snapshots, candidates, held fields, application callbacks and replies separately. Host network budgets remain independent. No allocation, storage or admission. Overflow or excessive URI size refuses with zero output.");
    try E.emitFn(&b, gpa, "glowcap_loam_graph_call_size_bound", &.{ "pages", "payload_bytes", "fields", "out_bytes" }, "Derive a conservative graph contribution to call_bytes for one complete preparation and replacement attempt. Each bound covers both the old and new population: pages counts children excluding the root, payload_bytes includes root and children, fields counts capability fields excluding resource bindings and page links. Includes streamed child snapshots, view and candidate inventories, C payload/field copies, both prepared callback page projections, and staged edges, with block headers, alignment and growth slack. The pinned old root stays borrowed. Add reference preparation, managed state, receipt data, argument projections, held occurrences, application callbacks and replies separately. Store staging, Rust buffers and Host network state remain independent. No allocation, storage or admission. Overflow refuses with zero output.");
    try E.emitFn(&b, gpa, "glowcap_loam_invocation_call_size_bound", &.{ "bounds", "out_bytes" }, "Derive a conservative managed-content contribution to call_bytes for one attempt. Counts retained input, private managed state, held occurrences, optional receipt encoding/replay, three C argument projections, policy output copies and owning reply conversion with physical block overhead. Argument bounds include the complete inbound vector; reply bounds must cover persisted receipts for the profile lifetime. Add reference preparation, graph work and application allocations separately. Single-record content/reference edits, resource/control edits, sharing, observation and external forwarding are separate paths. Store staging, Capabilities operations, registration, settlement arenas, Rust buffers and Host network state have independent owners. Pure scalar query: no allocation, traversal or admission. Overflow or invalid bounds refuse with zero output.");
    try E.emitFn(&b, gpa, "glowcap_loam_forwarding_size_bound", &.{ "bounds", "out_reply_bytes", "out_call_bytes" }, "Derive a fixed Host reply allowance and its retained Loam call contribution from the declared result shape. Includes owning value copies, placement padding, Call state, arena growth and block headers. Add inbound arguments, admission preparation and other callback demand separately. Private execution observers, C result projections, Host queues and transport storage have separate owners. Pure scalar query: no allocation, traversal or admission. Overflow or invalid bounds zero both outputs.");
    try E.assertAllEmitted(&b, step_name);
    try b.appendSlice(gpa, "#ifdef __cplusplus\n}\n#endif\n#endif\n");
    return b.toOwnedSlice(gpa);
}
