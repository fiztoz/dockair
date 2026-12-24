import Testing

@testable import DockAirCore

/// Every expected value is the answer of BuildKit 0.34.1's own parser and lexer, run through the
/// image resolution of container-builder-shim 0.13.3.
private func images(
    _ dockerfile: String, _ arguments: [String: String] = [:], platform: String = "linux/arm64",
    target: String = ""
) throws -> [String] {
    try dockerfileImages(dockerfile, arguments: arguments, platform: platform, target: target).map {
        $0.name + ($0.platform == "linux/arm64" ? "" : " " + $0.platform) + ($0.mounted ? " mounted" : "")
    }
}

@Test func dockerfileImagesAreThoseTheBuilderAsksFor() throws {
    let dockerfile = #"""
        # syntax=docker/dockerfile:1
        ARG REGISTRY=ghcr.io/team
        ARG TAG="3.22.1" VARIANT
        ARG BASE=${REGISTRY}/base:${TAG%.*}${VARIANT:+-$VARIANT}
        FROM --platform=$BUILDPLATFORM golang:1.25 AS Build
        RUN psql -c "SELECT * \
            # a comment in a continued command
        FROM users"
        RUN cat <<EOF > /etc/motd && cat <<-'END' >> /etc/motd
        FROM heredoc:1
        EOF
        COPY --from=heredoc:2 /a /b
        \#tEND
        COPY --from=tools:1 /bin/tool /bin/
        COPY --chown=1:1 --from=tools:1 /bin/other /bin/
        ONBUILD COPY --from=later:1 /a /b
        RUN --mount=type=bind,from=mounted:1,target=/m --mount=from=build,target=/b --mount=target=/c,from=tools:1 true
        FROM ${BASE} AS test
        COPY --from=build /out /out
        COPY --from=0 /out /out
        FROM build
        FROM scratch
        FROM --platform=linux/amd64 "debian:12"
        """#
    let others = ["debian:12 linux/amd64", "tools:1", "mounted:1 mounted"]
    #expect(try images(dockerfile, target: "test") == ["golang:1.25", "ghcr.io/team/base:3.22"] + others)
    #expect(
        try images(dockerfile, ["TAG": "4.0.2", "VARIANT": "slim"], target: "Test")
            == ["golang:1.25", "ghcr.io/team/base:4.0-slim"] + others)
    // A no-break space is part of the image's name, which is then not ASCII text. There is no stage `b`.
    #expect(throws: APIError.self) { try images("FROM a:1\u{A0}AS\u{A0}b\n") }
}

/// The shim asks for every base and copied image, BuildKit only for the mounted images that the target needs.
@Test func dockerfileImagesMountOnlyWhatTheTargetNeeds() throws {
    let dockerfile = """
        FROM a:1 AS lint
        RUN --mount=from=linter:1,target=/m true
        FROM a:1 AS base
        RUN --mount=from=for-base:1,target=/m true
        FROM a:1 AS copied
        RUN --mount=from=for-copied:1,target=/m true
        FROM a:1
        RUN --mount=from=for-numbered:1,target=/m true
        FROM a:1 AS mounted
        RUN --mount=from=for-mounted:1,target=/m true
        FROM base
        COPY --from=copied /a /a
        COPY --from=3 /a /a
        RUN --mount=from=MOUNTED,target=/m true
        """
    let needed = ["for-base:1", "for-copied:1", "for-numbered:1", "for-mounted:1"].map { $0 + " mounted" }
    #expect(try images(dockerfile) == ["a:1"] + needed)
    #expect(try images(dockerfile, target: "Lint") == ["a:1", "linter:1 mounted"])
}

@Test(arguments: [
    ("amd64", "amd64", " linux/amd64"), ("linux/x86_64", "amd64", " linux/amd64"),
    ("Linux/AMD64/v1", "amd64", " linux/amd64"), ("aarch64", "arm64", ""), ("linux/arm64/v8", "arm64", ""),
    ("linux", "arm64", ""), ("linux/arm", "armv7", " linux/arm/v7"),
])
func dockerfileImagesNamePlatformsAsTheBuilderDoes(spelling: String, target: String, platform: String) throws {
    #expect(try images("FROM --platform=\(spelling) a:1\n") == ["a:1" + platform])
    #expect(
        try images("FROM a:$TARGETARCH$TARGETVARIANT\n", platform: spelling) == ["a:" + target + platform])
}

/// The gateway must neither crash, nor hang, nor run out of memory on a small file.
@Test func dockerfileImagesLimitWhatADockerfileCanCost() throws {
    func nested(_ levels: Int) -> String {
        String(repeating: "${A:-", count: levels) + "x" + String(repeating: "}", count: levels)
    }
    #expect(try images("FROM \(nested(45))\n") == ["x"])
    #expect(throws: APIError.self) { try images("FROM \(nested(3000))\n") }
    /// Arguments whose last value is `value`, repeated 2^`times` times.
    func doubled(_ name: String, _ value: String, _ times: Int) -> String {
        (1...times).reduce("ARG \(name)0=\(value)\n") { $0 + "ARG \(name)\($1)=$\(name)\($1 - 1)$\(name)\($1 - 1)\n" }
    }
    #expect(throws: APIError.self) { try images(doubled("A", "0123456789", 40) + "FROM a:1\n") }
    // A regular expression that backtracks would need hours.
    let value = String(repeating: "a", count: 60)
    let pattern = String(repeating: "*a", count: 20) + "b"
    #expect(try images("ARG A=\(value)\nFROM x:${A#\(pattern)}\n") == ["x:" + value])
    // Without limits, these take minutes and 8 GB.
    let long = doubled("V", "a", 9) + doubled("P", "'*'", 13) + doubled("R", "b", 13)
    #expect(throws: APIError.self) {
        try images(long + "FROM x:" + String(repeating: "${V9/${P13}b/}", count: 1000) + "\n")
    }
    #expect(throws: APIError.self) {
        try images(long + "FROM x:" + String(repeating: "${V9//a/$R13}", count: 1000) + "\n")
    }
    #expect(throws: APIError.self) {
        try images(long + "FROM x:" + String(repeating: "\"$R13\"", count: 1000) + "\n")
    }
    // Swift compares text by its normal form, which takes seconds here.
    let marks = "x" + String(repeating: "\u{0301}\u{0323}", count: 500)
    #expect(throws: APIError.self) {
        try images(doubled("M", marks, 3) + (0..<900).map { "FROM ${M3}\($0)\n" }.joined())
    }
    // An ordinary pattern works on a long value.
    let token = String(repeating: "1.2", count: 2000)
    #expect(try images("FROM x:${A//./}\n", ["A": token]) == ["x:" + String(repeating: "12", count: 2000)])
}

@Test(arguments: [
    // The escape directive, a byte order mark and CRLF. The backslash after C: continues nothing.
    ("\u{FEFF}# escape=`\r\nFROM win`\r\ndows:1\r\nRUN dir C:\\\r\nFROM second:1\r\n", ["windows:1", "second:1"]),
    // A directive after a comment is only a comment.
    ("# comment\n# escape=`\nFROM a:1\nRUN x \\\n  FROM b:1\n", ["a:1"]),
    // A comment is a line whose first scalar is "#", whatever follows it.
    ("FROM a:1\nRUN x \\\n#\u{FE0F}\u{20E3} step\nFROM b:1\n", ["a:1"]),
    // Only spaces and tabs can follow the character that continues a line.
    ("FROM a:1\nRUN x \\ \t\nFROM b:1\nRUN x \\\u{A0}\n\u{2028}FROM c:1\n", ["a:1", "c:1"]),
    // Only an earlier stage hides an image of the same name.
    ("FROM node AS node\nFROM node\nFROM later\nFROM x:1 AS later\n", ["node", "later", "x:1"]),
    // None of these starts a heredoc.
    ("FROM a:1\nRUN x=$(( 1 << 4 )) && echo ${y^^}\nFROM b:1\n", ["a:1", "b:1"]),
    ("FROM a:1\nRUN echo \"<<EOF\" '<<EOF' a<<EOF \\<<EOF <<<EOF\nFROM b:1\n", ["a:1", "b:1"]),
    ("FROM a:1\nRUN [\"cat\", \"<<EOF\"]\nFROM b:1\n", ["a:1", "b:1"]),
    ("FROM a:1\nRUN cat <<\"\" > /f\nFROM b:1\n\nFROM c:1\n", ["a:1", "b:1", "c:1"]),
    ("FROM a:1\nRUN x << << <<'#e'\nFROM b:1\n#e\n", ["a:1", "b:1"]),
    // A variable in the name of a heredoc has no value yet, so it stays as it is. With a modifier there is no
    // heredoc, but the next word can still start one.
    ("FROM a:1\nRUN cat <<$EOF\nFROM b:1\n$EOF\nFROM c:1\n", ["a:1", "c:1"]),
    ("FROM a:1\nRUN cat <<#${E:-x}\nFROM b:1\n#${E:-x}\nFROM c:1\n", ["a:1", "b:1", "c:1"]),
    ("FROM a:1\nRUN x=$(( 1 << ${V:-2} )) && cat <<EOF\nFROM b:1\nEOF\nFROM c:1\n", ["a:1", "c:1"]),
    // The name of an argument can have letters of any script.
    ("ARG VERSI\u{D3}N=1\nFROM a:${VERSI\u{D3}N}\nFROM b:$VERSI\u{D3}N\n", ["a:1", "b:1"]),
    // A combining character makes no difference to the characters around it.
    ("ARG A=\u{0301}1\nFROM a:${A#?}\n", ["a:1"]),
    ("FROM a:1\nRUN cat <<\u{0301}EOF\nFROM b:1\nEOF\n\u{0301}EOF\nFROM c:1\n", ["a:1", "c:1"]),
    // The first default of a global argument stays, and a stage's own argument is not global.
    ("ARG A=1\nARG A=2\nFROM x:$A\nARG A=3\nFROM y:${A}\n", ["x:1", "y:1"]),
])
func dockerfileImagesFollowBuildKitLines(dockerfile: String, expected: [String]) throws {
    #expect(try images(dockerfile) == expected)
}

@Test(arguments: [
    ("$A", "1.2.3"), ("${A}", "1.2.3"), ("a${UNSET}b", "ab"), ("'$A'", "$A"), ("\"$A\"", "1.2.3"), ("\\$A", "$A"),
    ("${UNSET:-d}", "d"), ("${EMPTY:-d}", "d"), ("${EMPTY-d}", ""), ("${UNSET:-${A}}", "1.2.3"),
    ("${A:+s}", "s"), ("${EMPTY:+s}", ""), ("${EMPTY+s}", "s"), ("${A:?no}", "1.2.3"),
    ("${A#*.}", "2.3"), ("${A##*.}", "3"), ("${A%.*}", "1.2"), ("${A%%.*}", "1"), ("${A#1?}", "2.3"),
    ("${A/./-}", "1-2.3"), ("${A//./-}", "1-2-3"), ("${A/.*/}", "1"), ("${P#*/}", "b/c"), ("${P/\\//-}", "a-b/c"),
    ("${A%.?}", "1.2"), ("${A%%?.*}", ""), ("${A##*}", ""), ("${A//*/x}", "x"), ("${A//?/x}", "xxxxx"),
    ("${A//\\*/x}", "1.2.3"),
    ("${L#*}", "a\nb"), ("${L##*}", "\nb"), ("${L//*/x}", "x\nx"),
    ("$", "$"), ("$1", ""),
])
func dockerfileWordsExpandLikeBuildKit(word: String, expected: String) throws {
    let values = ["A": "1.2.3", "EMPTY": "", "P": "a/b/c", "L": "a\nb"]
    #expect(try expandDockerfileWord(word, values, escape: "\\") == expected)
}

@Test(arguments: ["${UNSET:?no}", "${A", "${}", "'a", "\"a", "${A^^}", "${A:1}", "${A#\\a}"])
func dockerfileWordsThatBuildKitRefuses(word: String) {
    #expect(throws: APIError.self) { try expandDockerfileWord(word, ["A": "1"], escape: "\\") }
}
