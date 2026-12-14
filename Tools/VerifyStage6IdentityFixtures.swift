import CryptoKit
import Foundation

/// Synthetic stage 6 identity/resume fixtures. No real accounts, cookies,
/// tokens, or external hosts are used.
enum VerifyStage6IdentityFixtures {
    @MainActor
    static func run(check: (Bool, String) -> Void) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-stage6-id-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            check(false, "fixture temp directory can be created: \(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: root) }

        // MARK: - 1. Full-prefix SHA-256 verification gating and success

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let remote = syntheticBytes(count: Int(total), seed: 7)
            let localPrefix = Data(remote[0..<Int(prefix)])
            let destination = root.appendingPathComponent("full-prefix.bin")
            try writeContiguousPartial(at: destination, bytes: localPrefix)

            let candidate = URL(string: "https://origin.example.test/full-prefix.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let remotePrefixSHA = sha256Hex(Data(remote[0..<Int(prefix)]))

            let verifier = makeVerifier(resolved: resolved) { _, start, end, _, _, computeSHA256, _ in
                if start == 0 && end == 0 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, 0, total),
                        contentLength: 1,
                        etag: "\"v1\"",
                        wireBytes: 1
                    )
                }
                if start == 0 && end == Int64(prefix - 1) {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, prefix - 1, total),
                        contentLength: prefix,
                        etag: "\"v1\"",
                        wireBytes: prefix,
                        sha256: computeSHA256 ? remotePrefixSHA : nil
                    )
                }
                return response(url: candidate, statusCode: 500, contentLength: 0)
            }

            let gated = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: false
            )
            if case .requiresPrefixVerification(let prefixLength, _, _, _) = gated {
                check(prefixLength == prefix, "full-prefix: gated verification reports the local prefix length")
            } else {
                check(false, "full-prefix: verification is gated when full-prefix reads are not allowed")
            }

            let verified = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .verifiedDirectResume(_, _, let resumeOffset, let wireBytes, _) = verified {
                check(resumeOffset == prefix, "full-prefix: verified resume starts at the local prefix")
                check(wireBytes > 0, "full-prefix: verification tracks received wire bytes")
            } else {
                check(false, "full-prefix: matching prefix SHA-256 verifies direct resume")
            }
        } catch {
            check(false, "full-prefix fixture setup failed: \(error)")
        }

        // MARK: - 2. File B: same size/boundaries, one middle byte differs

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let fileA = syntheticBytes(count: Int(total), seed: 11)
            var fileB = fileA
            fileB[256] ^= 0xFF
            check(
                fileA.count == fileB.count
                    && Data(fileA[0..<64]) == Data(fileB[0..<64])
                    && Data(fileA[(Int(total) - 64)..<Int(total)]) == Data(fileB[(Int(total) - 64)..<Int(total)])
                    && Data(fileA[256..<257]) != Data(fileB[256..<257]),
                "file B: size and first/last 64 bytes match while one middle byte differs"
            )

            let destination = root.appendingPathComponent("file-b.bin")
            try writeContiguousPartial(at: destination, bytes: Data(fileA[0..<Int(prefix)]))
            let candidate = URL(string: "https://origin.example.test/file-b.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let remotePrefixSHA = sha256Hex(Data(fileB[0..<Int(prefix)]))

            let verifier = makeVerifier(resolved: resolved) { _, start, end, _, _, computeSHA256, _ in
                if start == 0 && end == 0 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, 0, total),
                        contentLength: 1,
                        etag: "\"file-b\"",
                        wireBytes: 1
                    )
                }
                if start == 0 && end == prefix - 1 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, prefix - 1, total),
                        contentLength: prefix,
                        etag: "\"file-b\"",
                        wireBytes: prefix,
                        sha256: computeSHA256 ? remotePrefixSHA : nil
                    )
                }
                return response(url: candidate, statusCode: 500, contentLength: 0)
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .mismatch = outcome {
                check(true, "file B: one mid-prefix byte difference is a mismatch")
            } else {
                check(false, "file B: matching size and boundaries must not hide a mid-prefix byte change")
            }
        } catch {
            check(false, "file B fixture setup failed: \(error)")
        }

        // MARK: - 3. Cross-origin identical strong ETag is never Tier 1 proof

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let remote = syntheticBytes(count: Int(total), seed: 13)
            let destination = root.appendingPathComponent("cross-origin.bin")
            try writeContiguousPartial(at: destination, bytes: Data(remote[0..<Int(prefix)]))

            let candidate = URL(string: "https://new.example.test/cross-origin.bin")!
            let job = makeJob(
                destination: destination,
                total: total,
                metadata: metadata(
                    total: total,
                    originHost: "old.example.test",
                    canonicalURL: "https://old.example.test/cross-origin.bin",
                    strongETag: "\"same-etag\""
                )
            )
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let verifier = makeVerifier(resolved: resolved) { _, start, end, _, _, _, _ in
                if start == 0 && end == 0 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, 0, total),
                        contentLength: 1,
                        etag: "\"same-etag\"",
                        wireBytes: 1
                    )
                }
                return response(url: candidate, statusCode: 500, contentLength: 0)
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: false
            )
            if case .requiresPrefixVerification = outcome {
                check(true, "cross-origin: identical strong ETag alone requires prefix verification")
            } else {
                check(false, "cross-origin: identical strong ETag must never auto-approve Tier 1")
            }
        } catch {
            check(false, "cross-origin fixture setup failed: \(error)")
        }

        // MARK: - 4. HTTP 200 on resume

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let bytes = syntheticBytes(count: Int(total), seed: 17)
            let destination = root.appendingPathComponent("http-200.bin")
            try writeContiguousPartial(at: destination, bytes: Data(bytes[0..<Int(prefix)]))
            let candidate = URL(string: "https://origin.example.test/http-200.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let verifier = makeVerifier(resolved: resolved) { _, _, _, _, _, _, _ in
                response(url: candidate, statusCode: 200, contentLength: total, wireBytes: total)
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .rangeUnsupported = outcome {
                check(true, "HTTP 200: resuming a non-empty prefix is rejected")
            } else {
                check(false, "HTTP 200: resuming a non-empty prefix must be rejected")
            }

            do {
                _ = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                    statusCode: 200,
                    currentOffset: 512,
                    contentRangeHeader: nil,
                    contentLength: total,
                    contentEncoding: nil,
                    responseRawETag: nil,
                    responseLastModified: nil,
                    pinnedValidator: nil,
                    expectedTotal: total,
                    strict206Only: true
                )
                check(false, "HTTP 200: strict resume validator blocks append")
            } catch let error as StrictResumeValidationError {
                check(
                    error == .unexpectedHTTP200OnResume,
                    "HTTP 200: strict resume validator raises unexpectedHTTP200OnResume"
                )
            } catch {
                check(false, "HTTP 200: unexpected validator error \(error)")
            }
        } catch {
            check(false, "HTTP 200 fixture setup failed: \(error)")
        }

        // MARK: - 5. Invalid Content-Range

        do {
            _ = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                statusCode: 206,
                currentOffset: 512,
                contentRangeHeader: "bytes 0-511/2048",
                contentLength: 512,
                contentEncoding: nil,
                responseRawETag: "\"v1\"",
                responseLastModified: nil,
                pinnedValidator: nil,
                expectedTotal: 2048,
                strict206Only: true
            )
            check(false, "Content-Range: wrong start is rejected")
        } catch let error as StrictResumeValidationError {
            if case .invalidContentRange = error {
                check(true, "Content-Range: wrong start raises invalidContentRange")
            } else {
                check(false, "Content-Range: wrong start raised \(error)")
            }
        } catch {
            check(false, "Content-Range: unexpected wrong-start error \(error)")
        }

        do {
            _ = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                statusCode: 206,
                currentOffset: 512,
                contentRangeHeader: "bytes 512-1023/4096",
                contentLength: 512,
                contentEncoding: nil,
                responseRawETag: "\"v1\"",
                responseLastModified: nil,
                pinnedValidator: nil,
                expectedTotal: 2048,
                strict206Only: true
            )
            check(false, "Content-Range: mismatched total is rejected")
        } catch let error as StrictResumeValidationError {
            if case .invalidContentRange = error {
                check(true, "Content-Range: mismatched total raises invalidContentRange")
            } else {
                check(false, "Content-Range: mismatched total raised \(error)")
            }
        } catch {
            check(false, "Content-Range: unexpected total error \(error)")
        }

        // MARK: - 6. HTTP 416

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let bytes = syntheticBytes(count: Int(total), seed: 19)
            let destination = root.appendingPathComponent("http-416.bin")
            try writeContiguousPartial(at: destination, bytes: Data(bytes[0..<Int(prefix)]))
            let candidate = URL(string: "https://origin.example.test/http-416.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let verifier = makeVerifier(resolved: resolved) { _, _, _, _, _, _, _ in
                response(url: candidate, statusCode: 416, contentLength: 0)
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .rangeUnsupported = outcome {
                check(true, "HTTP 416: verifier returns rangeUnsupported")
            } else {
                check(false, "HTTP 416: verifier must return rangeUnsupported")
            }

            do {
                _ = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                    statusCode: 416,
                    currentOffset: 512,
                    contentRangeHeader: nil,
                    contentLength: 0,
                    contentEncoding: nil,
                    responseRawETag: nil,
                    responseLastModified: nil,
                    pinnedValidator: nil,
                    expectedTotal: total,
                    strict206Only: true
                )
                check(false, "HTTP 416: strict validator rejects the range")
            } catch let error as StrictResumeValidationError {
                check(
                    error == .rangeNotSatisfiable,
                    "HTTP 416: strict validator raises rangeNotSatisfiable"
                )
            } catch {
                check(false, "HTTP 416: unexpected validator error \(error)")
            }
        } catch {
            check(false, "HTTP 416 fixture setup failed: \(error)")
        }

        // MARK: - 7. gzip Content-Encoding

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let bytes = syntheticBytes(count: Int(total), seed: 23)
            let destination = root.appendingPathComponent("gzip.bin")
            try writeContiguousPartial(at: destination, bytes: Data(bytes[0..<Int(prefix)]))
            let candidate = URL(string: "https://origin.example.test/gzip.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let verifier = makeVerifier(resolved: resolved) { _, _, _, _, _, _, _ in
                response(
                    url: candidate,
                    statusCode: 206,
                    contentRange: (0, 0, total),
                    contentLength: 1,
                    etag: "\"v1\"",
                    contentEncoding: "gzip",
                    wireBytes: 1
                )
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .rangeUnsupported = outcome {
                check(true, "gzip: verifier returns rangeUnsupported")
            } else {
                check(false, "gzip: verifier must return rangeUnsupported")
            }

            do {
                _ = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                    statusCode: 206,
                    currentOffset: 512,
                    contentRangeHeader: "bytes 512-1023/2048",
                    contentLength: 512,
                    contentEncoding: "gzip",
                    responseRawETag: "\"v1\"",
                    responseLastModified: nil,
                    pinnedValidator: nil,
                    expectedTotal: total,
                    strict206Only: true
                )
                check(false, "gzip: strict validator rejects compressed responses")
            } catch let error as StrictResumeValidationError {
                check(
                    error == .unsupportedContentEncoding("gzip"),
                    "gzip: strict validator raises unsupportedContentEncoding(gzip)"
                )
            } catch {
                check(false, "gzip: unexpected validator error \(error)")
            }
        } catch {
            check(false, "gzip fixture setup failed: \(error)")
        }

        // MARK: - 8. Validator drift between probe and prefix read

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let bytes = syntheticBytes(count: Int(total), seed: 29)
            let destination = root.appendingPathComponent("validator-drift.bin")
            try writeContiguousPartial(at: destination, bytes: Data(bytes[0..<Int(prefix)]))
            let candidate = URL(string: "https://origin.example.test/validator-drift.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let prefixSHA = sha256Hex(Data(bytes[0..<Int(prefix)]))

            let verifier = makeVerifier(resolved: resolved) { _, start, end, _, _, computeSHA256, _ in
                if start == 0 && end == 0 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, 0, total),
                        contentLength: 1,
                        etag: "\"v1\"",
                        wireBytes: 1
                    )
                }
                if start == 0 && end == prefix - 1 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, prefix - 1, total),
                        contentLength: prefix,
                        etag: "\"v2\"",
                        wireBytes: prefix,
                        sha256: computeSHA256 ? prefixSHA : nil
                    )
                }
                return response(url: candidate, statusCode: 500, contentLength: 0)
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .mismatch = outcome {
                check(true, "validator drift: probe/prefix ETag change returns mismatch")
            } else {
                check(false, "validator drift: probe/prefix ETag change must return mismatch")
            }

            do {
                _ = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                    statusCode: 206,
                    currentOffset: 512,
                    contentRangeHeader: "bytes 512-1023/2048",
                    contentLength: 512,
                    contentEncoding: nil,
                    responseRawETag: "\"v2\"",
                    responseLastModified: nil,
                    pinnedValidator: "\"v1\"",
                    expectedTotal: total,
                    strict206Only: true
                )
                check(false, "validator drift: strict validator rejects the changed ETag")
            } catch let error as StrictResumeValidationError {
                if case .validatorChangedBetweenVerifyAndResume(let expected, let actual) = error {
                    check(
                        expected == "\"v1\"" && actual == "\"v2\"",
                        "validator drift: strict validator reports expected and actual ETags"
                    )
                } else {
                    check(false, "validator drift: strict validator raised \(error)")
                }
            } catch {
                check(false, "validator drift: unexpected validator error \(error)")
            }
        } catch {
            check(false, "validator drift fixture setup failed: \(error)")
        }

        // MARK: - 9. Truncated or oversized prefix body

        do {
            let total: Int64 = 2048
            let prefix: Int64 = 512
            let bytes = syntheticBytes(count: Int(total), seed: 31)
            let destination = root.appendingPathComponent("truncated.bin")
            try writeContiguousPartial(at: destination, bytes: Data(bytes[0..<Int(prefix)]))
            let candidate = URL(string: "https://origin.example.test/truncated.bin")!
            let job = makeJob(destination: destination, total: total, metadata: metadata(total: total))
            let resolved = resolvedLink(candidate: candidate, direct: candidate, total: total)
            let prefixSHA = sha256Hex(Data(bytes[0..<Int(prefix)]))

            let verifier = makeVerifier(resolved: resolved) { _, start, end, _, _, computeSHA256, _ in
                if start == 0 && end == 0 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, 0, total),
                        contentLength: 1,
                        etag: "\"v1\"",
                        wireBytes: 1
                    )
                }
                if start == 0 && end == prefix - 1 {
                    return response(
                        url: candidate,
                        statusCode: 206,
                        contentRange: (0, prefix - 1, total),
                        contentLength: prefix,
                        etag: "\"v1\"",
                        wireBytes: prefix,
                        sha256: computeSHA256 ? prefixSHA : nil,
                        bodyTooShortOrLong: true
                    )
                }
                return response(url: candidate, statusCode: 500, contentLength: 0)
            }

            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .rangeUnsupported = outcome {
                check(true, "prefix body: truncated/oversized body returns rangeUnsupported")
            } else {
                check(false, "prefix body: truncated/oversized body must return rangeUnsupported")
            }
        } catch {
            check(false, "prefix body fixture setup failed: \(error)")
        }

        // MARK: - 10. Sparse aria2 control file

        do {
            let pieceLength: UInt32 = 16
            let totalLength: UInt64 = 64
            let destination = root.appendingPathComponent("sparse-aria2.bin")
            try Data(repeating: 0x5A, count: Int(totalLength)).write(to: destination)
            let control = aria2Control(
                bitfield: 0b1010_0000,
                pieceLength: pieceLength,
                totalLength: totalLength,
                inFlightPieces: 0
            )
            try control.write(to: URL(fileURLWithPath: destination.path + ".aria2"))

            if let summary = Aria2ControlStateSummary.parse(data: control) {
                check(summary.hasSparseHoles, "aria2 sparse: parser detects sparse holes")
                check(
                    summary.contiguousCompletedPieces == 1,
                    "aria2 sparse: only the leading contiguous piece is confirmed"
                )
            } else {
                check(false, "aria2 sparse: control file parses")
            }

            let job = makeJob(destination: destination, total: Int64(totalLength), metadata: [:])
            let inspection = try LocalPartialInspection.inspect(job: job, computePrefixHash: true)
            check(
                inspection.incompatibleReason != nil,
                "aria2 sparse: inspection reports an incompatible partial state"
            )

            let candidate = URL(string: "https://origin.example.test/sparse-aria2.bin")!
            let verifier = makeVerifier(
                resolved: resolvedLink(candidate: candidate, direct: candidate, total: Int64(totalLength))
            ) { _, _, _, _, _, _, _ in
                response(url: candidate, statusCode: 500, contentLength: 0)
            }
            let outcome = await verifier.verify(
                job: job,
                candidateURLString: candidate.absoluteString,
                allowFullPrefixRead: true
            )
            if case .incompatiblePartialState = outcome {
                check(true, "aria2 sparse: verifier returns incompatiblePartialState")
            } else {
                check(false, "aria2 sparse: verifier must refuse the sparse control state")
            }
        } catch {
            check(false, "aria2 sparse fixture setup failed: \(error)")
        }

        // MARK: - 11. Contiguous aria2 control file

        do {
            let pieceLength: UInt32 = 16
            let totalLength: UInt64 = 64
            let destination = root.appendingPathComponent("contiguous-aria2.bin")
            try Data(repeating: 0x33, count: Int(totalLength)).write(to: destination)
            let control = aria2Control(
                bitfield: 0b1100_0000,
                pieceLength: pieceLength,
                totalLength: totalLength,
                inFlightPieces: 0
            )
            try control.write(to: URL(fileURLWithPath: destination.path + ".aria2"))

            if let summary = Aria2ControlStateSummary.parse(data: control) {
                check(!summary.hasSparseHoles, "aria2 contiguous: parser sees no sparse holes")
                check(summary.numInFlightPieces == 0, "aria2 contiguous: no in-flight pieces remain")
                check(
                    summary.contiguousCompletedPieces == 2
                        && summary.contiguousByteLength == Int64(2 * pieceLength),
                    "aria2 contiguous: two completed pieces form the contiguous prefix"
                )
            } else {
                check(false, "aria2 contiguous: control file parses")
            }

            let job = makeJob(destination: destination, total: Int64(totalLength), metadata: [:])
            let inspection = try LocalPartialInspection.inspect(job: job, computePrefixHash: true)
            check(inspection.incompatibleReason == nil, "aria2 contiguous: partial state is compatible")
            check(
                inspection.confirmedPrefixLength == Int64(2 * pieceLength),
                "aria2 contiguous: confirmed prefix equals 2 * pieceLength"
            )
        } catch {
            check(false, "aria2 contiguous fixture setup failed: \(error)")
        }

        // MARK: - 12. Identity URL sanitisation

        if let raw = URL(
            string: "https://user:pass@example.test/file.bin?id=abc&token=secret&rlkey=dropbox-key&sig=signature&expires=123#fragment"
        ) {
            let sanitized = DownloadIdentityEvidence.sanitizeIdentityURL(raw)
            check(!sanitized.contains("user"), "sanitize URL: userinfo is removed")
            check(!sanitized.contains("pass"), "sanitize URL: password is removed")
            check(!sanitized.contains("token="), "sanitize URL: token query is removed")
            check(!sanitized.contains("sig="), "sanitize URL: sig query is removed")
            check(!sanitized.contains("expires="), "sanitize URL: expires query is removed")
            check(sanitized.contains("id=abc"), "sanitize URL: safe id is preserved")
            check(sanitized.contains("rlkey=dropbox-key"), "sanitize URL: safe rlkey is preserved")
            check(
                sanitized == "https://example.test/file.bin?id=abc&rlkey=dropbox-key",
                "sanitize URL: canonical safe form is produced"
            )
        } else {
            check(false, "sanitize URL: synthetic URL parses")
        }
    }

    // MARK: - Fixture helpers

    private static func makeJob(
        destination: URL,
        total: Int64,
        metadata: [String: String]
    ) -> DownloadJob {
        DownloadJob(
            accountID: "stage6-fixture",
            remoteName: "",
            publicKey: nil,
            providerID: .http,
            engineID: .publicHTTP,
            resourceType: .file,
            sourcePath: "https://example.test/source/fixture.bin",
            name: "fixture.bin",
            isDirectory: false,
            destinationURL: destination,
            expectedSize: total,
            allowOverwrite: false,
            metadata: metadata
        )
    }

    private static func metadata(
        total: Int64,
        originHost: String? = nil,
        canonicalURL: String? = nil,
        strongETag: String? = nil
    ) -> [String: String] {
        var evidence = DownloadIdentityEvidence(providerID: .http, expectedTotalSize: total)
        evidence.originHost = originHost
        evidence.canonicalURL = canonicalURL
        evidence.strongETag = strongETag
        return evidence.applying(to: [:])
    }

    private static func resolvedLink(
        candidate: URL,
        direct: URL,
        total: Int64
    ) -> ResolvedLink {
        ResolvedLink(
            providerID: .http,
            originalURL: candidate,
            normalizedURL: candidate,
            resourceType: .file,
            name: "fixture.bin",
            size: total,
            metadata: [:],
            availableActions: [.download],
            payload: ["directURL": direct.absoluteString]
        )
    }

    private static func makeVerifier(
        resolved: ResolvedLink,
        fetchRange: @escaping DownloadLinkReplacementVerifier.RangeFetchFn
    ) -> DownloadLinkReplacementVerifier {
        DownloadLinkReplacementVerifier(
            allowLoopbackForTesting: false,
            resolveLink: { _ in resolved },
            fetchRange: fetchRange
        )
    }

    private static func response(
        url: URL,
        statusCode: Int,
        contentRange: (start: Int64, end: Int64, total: Int64)? = nil,
        contentLength: Int64?,
        etag: String? = nil,
        contentEncoding: String? = nil,
        wireBytes: Int64 = 0,
        sha256: String? = nil,
        bodyTooShortOrLong: Bool = false
    ) -> HTTPRangeProbeResponse {
        HTTPRangeProbeResponse(
            statusCode: statusCode,
            finalURL: url,
            contentType: "application/octet-stream",
            contentDispositionAttachment: true,
            contentEncoding: contentEncoding,
            contentRangeStart: contentRange?.start,
            contentRangeEnd: contentRange?.end,
            contentRangeTotal: contentRange?.total,
            contentLength: contentLength,
            rawETag: etag,
            lastModified: nil,
            wireBytesReceived: wireBytes,
            sha256Digest: sha256,
            htmlSniffed: false,
            bodyTooShortOrLong: bodyTooShortOrLong
        )
    }

    private static func writeContiguousPartial(
        at destination: URL,
        bytes: Data,
        etag: String? = nil
    ) throws {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let part = parent.appendingPathComponent(".\(destination.lastPathComponent).downdone-part")
        try bytes.write(to: part)

        var sidecar: [String: String] = ["identity": "stage6-fixture"]
        if let etag {
            sidecar["etag"] = etag
        }
        let sidecarData = try JSONSerialization.data(withJSONObject: sidecar, options: [.sortedKeys])
        try sidecarData.write(to: part.appendingPathExtension("json"))
    }

    private static func aria2Control(
        bitfield: UInt8,
        pieceLength: UInt32,
        totalLength: UInt64,
        inFlightPieces: UInt32
    ) -> Data {
        var data = Data()
        appendUInt16BE(1, to: &data)
        appendUInt32BE(0, to: &data)                 // extension flags
        appendUInt32BE(0, to: &data)                 // info hash length
        appendUInt32BE(pieceLength, to: &data)
        appendUInt64BE(totalLength, to: &data)
        appendUInt64BE(0, to: &data)                 // uploaded length
        appendUInt32BE(1, to: &data)                 // bitfield length
        data.append(bitfield)
        appendUInt32BE(inFlightPieces, to: &data)
        return data
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt64BE(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    private static func syntheticBytes(count: Int, seed: UInt8) -> Data {
        var data = Data(count: count)
        for index in 0..<count {
            data[index] = UInt8((index &* 37 &+ Int(seed)) & 0xFF)
        }
        return data
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
