# Offline binary (bytes) raw-HTTP-body conformance test (aws#30). Proves the
# PARALLEL bytes raw-body channel carries and SigV4-signs an
# application/octet-stream httpPayload blob BYTE-EXACT end to end, with no live
# AWS calls.
#
# Background: `str` is immutable UTF-8 (zaplang-io/zap D-0025) with no lossless
# `bytes`->`str` (1-arg `str(bytes)` = the CPython `b'...'` repr post zap#2178;
# 2-arg `str(bytes, enc)` = strict decode that raises on non-UTF-8). So a binary
# blob — embedded NUL / 0xFF / lone continuation bytes — CANNOT round-trip
# through the str body channel. aws#30 adds `binding.with_payload_bytes` +
# `binding.binding_sign_bytes*` (and the rest-json / rest-xml `*_raw_payload_bytes`
# / `*_sign_bytes` wrappers) that carry the member's exact bytes through a
# dedicated bytes channel, returning the wire request as `bytes`.
#
# This fixture asserts, for several binary bodies:
#   * x-amz-content-sha256 is SHA-256 of the RAW BYTES (not of a repr/decoded
#     form) — printed directly AND present in the signed head;
#   * content-length is the raw byte count;
#   * the SigV4 signature is the known-answer value (pinned AWS example creds +
#     timestamp), reproduced independently by tools/verify_vectors.py;
#   * the wire body is the raw bytes appended VERBATIM — `body-hex` equals the
#     input hex, proving neither a `b'...'` repr nor a UTF-8-mangled form is
#     emitted — including an EMPTY body, a body with query params, a body with
#     list-valued (multi_query) params, and an S3 (rest-xml) object-key path
#     that exercises the S3 canonical-URI branch.
#
# REGRESSION: the str document / str raw-payload path is untouched — every
# existing str-body fixture (restjson_binding, multi_query_binding, restxml_codec,
# sigv4_vectors, service_signing, …) keeps its pinned bytes, because
# `with_payload` clears `is_raw_bytes` and the str signers are unchanged. The
# direct `HttpBinding(...)` builders in those fixtures gain only the two new
# defaulted fields (is_raw_bytes=False, raw_body=bytes()), so their output does
# not move.

import aws_core.binding
import aws_core.core
import aws_core.restjson
import aws_core.restxml
import crypto
import hex

# Build the base binding (no payload yet) for `method` over `path_template`,
# carrying the given decoded single-valued query and list-valued multi_query.
# Mirrors aws.binding.new_binding but lets a test seed labels/query/multi_query
# without mutating struct fields.
def base_binding(
    str method,
    str path_template,
    dict[str, str] labels,
    dict[str, str] greedy,
    dict[str, str] query,
    dict[str, list[str]] multi_query,
) -> binding.HttpBinding:
    return binding.HttpBinding(
        method=method,
        path_template=path_template,
        labels=labels,
        greedy_labels=greedy,
        query=query,
        multi_query=multi_query,
        headers={},
        prefix_header_prefix="",
        prefix_headers={},
        payload_kind=binding.PayloadKind.Empty,
        body="",
        content_type="",
        is_raw_bytes=False,
        raw_body=bytes(),
    )

# Print the derived facts + the signed wire request for a rest-json binary body,
# splitting the returned wire bytes into the ASCII head (decoded + printed as the
# golden request text) and the raw body (printed as hex + checked verbatim). The
# body is the LAST `len(raw)` bytes of the wire (the head is appended before it),
# so `wire[hlen:total]` is the exact on-wire body. The caller prints the
# "### name ###" banner so this helper's call stays short.
def report_json(
    core.Credentials creds,
    binding.HttpBinding b,
    bytes raw,
    str service,
    str region,
    str host,
    str amz,
    str ds,
):
    print("payload-sha256=" + crypto.sha256(raw))
    print("content-length=" + str(len(raw)))
    auto req = binding.binding_request(b, service, region, host, amz)
    auto sig = binding.binding_signature_bytes_mq(
        creds,
        req,
        raw,
        b.multi_query,
        amz,
        ds,
    )
    print("signature=" + sig)
    auto wire = restjson.rest_json_sign_bytes(
        creds,
        b,
        service,
        region,
        host,
        amz,
        ds,
    )
    auto total = len(wire)
    auto blen = len(raw)
    auto hlen = total - blen
    auto head = wire[0:hlen]
    auto body = wire[hlen:total]
    print(str(head, "utf-8"))
    print("body-hex=" + hex.encode(body))
    print("input-hex=" + hex.encode(raw))
    if hex.encode(body) == hex.encode(raw):
        print("body-verbatim=yes")
    else:
        print("body-verbatim=no")

def main():
    auto creds = core.credentials(
        "AKIDEXAMPLE",
        "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    )
    auto region = "us-east-1"
    auto service = "execute-api"
    auto host = "example.execute-api.us-east-1.amazonaws.com"
    auto amz = "20150830T123600Z"
    auto ds = "20150830"
    dict[str, str] no_greedy = {}
    dict[str, str] no_query = {}
    dict[str, list[str]] no_multi = {}

    # --- 1. binary octet-stream body: embedded NUL (start + middle), 0xFF, a
    #        lone 0x80 continuation and a 0xC0 lead byte (all invalid UTF-8) -----
    dict[str, str] labels1 = {}
    labels1["Id"] = "blob1"
    auto raw1 = bytes([0, 255, 254, 128, 127, 192, 65, 0, 66, 255, 16, 1])
    auto b1 = restjson.rest_json_raw_payload_bytes(
        base_binding("PUT", "/raw/{Id}", labels1, no_greedy, no_query, no_multi),
        raw1,
        "application/octet-stream",
    )
    print("### rest-json binary raw payload (NUL/0xFF/non-UTF-8) ###")
    report_json(creds, b1, raw1, service, region, host, amz, ds)

    # --- 2. EMPTY raw body (len 0) — the empty-blob upload ---------------------
    dict[str, str] labels2 = {}
    labels2["Id"] = "empty"
    auto raw2 = bytes([])
    auto b2 = restjson.rest_json_raw_payload_bytes(
        base_binding("PUT", "/raw/{Id}", labels2, no_greedy, no_query, no_multi),
        raw2,
        "application/octet-stream",
    )
    print("### rest-json empty raw payload ###")
    report_json(creds, b2, raw2, service, region, host, amz, ds)

    # --- 3. binary body + a single-valued query param (coexistence) ------------
    dict[str, str] labels3 = {}
    labels3["Id"] = "blob3"
    dict[str, str] q3 = {}
    q3["mode"] = "fast"
    q3["q"] = "a b"
    auto raw3 = bytes([222, 173, 190, 239, 0])
    auto b3 = restjson.rest_json_raw_payload_bytes(
        base_binding("POST", "/raw/{Id}", labels3, no_greedy, q3, no_multi),
        raw3,
        "application/octet-stream",
    )
    print("### rest-json binary raw payload + query ###")
    report_json(creds, b3, raw3, service, region, host, amz, ds)

    # --- 4. binary body + list-valued (multi_query) members --------------------
    dict[str, str] labels4 = {}
    labels4["Id"] = "blob4"
    dict[str, str] q4 = {}
    q4["mode"] = "fast"
    dict[str, list[str]] mq4 = {}
    mq4["id"] = ["b", "a"]
    mq4["tag"] = ["x y", "z"]
    auto raw4 = bytes([1, 2, 255, 0, 128])
    auto b4 = restjson.rest_json_raw_payload_bytes(
        base_binding("POST", "/items/{Id}", labels4, no_greedy, q4, mq4),
        raw4,
        "application/octet-stream",
    )
    print("### rest-json binary raw payload + multi_query ###")
    report_json(creds, b4, raw4, service, region, host, amz, ds)

    # --- 5. S3 object PUT via rest-xml bytes channel (S3 canonical-URI branch
    #        + greedy key path + a realistic binary payload: PNG magic + NUL) ----
    print("### rest-xml S3 PutObject binary body ###")
    auto s3_service = "s3"
    auto s3_host = "examplebucket.s3.amazonaws.com"
    dict[str, str] s3_labels = {}
    s3_labels["Bucket"] = "examplebucket"
    dict[str, str] s3_greedy = {}
    s3_greedy["Key"] = "photos/w b.png"
    auto raw5 = bytes([137, 80, 78, 71, 13, 10, 26, 10, 0, 255])
    auto sb = restxml.rest_xml_raw_payload_bytes(
        base_binding(
            "PUT",
            "/{Bucket}/{Key+}",
            s3_labels,
            s3_greedy,
            no_query,
            no_multi,
        ),
        raw5,
        "application/octet-stream",
    )
    print("payload-sha256=" + crypto.sha256(raw5))
    print("content-length=" + str(len(raw5)))
    auto s3_wire = restxml.rest_xml_sign_bytes(
        creds,
        sb,
        s3_service,
        region,
        s3_host,
        amz,
        ds,
    )
    auto s3_total = len(s3_wire)
    auto s3_blen = len(raw5)
    auto s3_hlen = s3_total - s3_blen
    auto s3_head = s3_wire[0:s3_hlen]
    auto s3_body = s3_wire[s3_hlen:s3_total]
    print(str(s3_head, "utf-8"))
    print("body-hex=" + hex.encode(s3_body))
    print("input-hex=" + hex.encode(raw5))
    if hex.encode(s3_body) == hex.encode(raw5):
        print("body-verbatim=yes")
    else:
        print("body-verbatim=no")
