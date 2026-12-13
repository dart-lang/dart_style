// Copyright (c) 2024, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import '../back_end/code_writer.dart';
import 'piece.dart';

/// A simple atomic piece of code.
///
/// This may represent a series of tokens where no split can occur between them.
/// It may also contain one or more comments.
sealed class TextPiece extends Piece {
  /// RegExp that matches any valid Dart line terminator.
  static final _lineTerminatorPattern = RegExp(r'\r\n?|\n');

  /// The lines of text in this piece.
  ///
  /// Most [TextPieces] will contain only a single line, but a piece for a
  /// multi-line string or comment will have multiple lines. These are stored
  /// as separate lines so that line splitting can calculate the width of
  /// each line independently.
  final List<String> _lines = [''];

  /// Whether the code in this piece is considered to be "soft" code.
  ///
  /// See [FormattingStyle.useSoftOverflow] for more details.
  final bool isSoft;

  /// The offset from the beginning of [text] where the selection starts, or
  /// `null` if the selection does not start within this chunk.
  int? _selectionStart;

  /// The offset from the beginning of [text] where the selection ends, or
  /// `null` if the selection does not start within this chunk.
  int? _selectionEnd;

  new({required bool soft}) : isSoft = soft;

  /// Append [text] to the end of this piece.
  ///
  /// If [text] may contain any newline characters, then [multiline] must be
  /// `true`.
  ///
  /// If [selectionStart] and/or [selectionEnd] are given, then notes that the
  /// corresponding selection markers appear that many code units from where
  /// [text] will be appended.
  void append(
    String text, {
    bool multiline = false,
    int? selectionStart,
    int? selectionEnd,
  }) {
    if (selectionStart != null) {
      _selectionStart = _adjustSelection(selectionStart);
    }

    if (selectionEnd != null) {
      _selectionEnd = _adjustSelection(selectionEnd);
    }

    // Note: This code is performance sensitive. When editing, use the
    // benchmarks to avoid regressing performance.

    if (multiline) {
      var lines = text.split(_lineTerminatorPattern);

      // Normalize comment line endings, but preserve the exact separators
      // between the lines of a string literal, including a lone CR.
      if (this case CodePiece piece when lines.length > 1) {
        piece._lineEndings = [
          for (var match in _lineTerminatorPattern.allMatches(text)) match[0]!,
        ];
      }

      // Append the first line to the end of the previous line, if any.
      if (_lines.last.isEmpty) {
        _lines.last = lines[0];
      } else {
        _lines.last += lines[0];
      }

      // Add the remaining lines.
      for (var i = 1; i < lines.length; i++) {
        _lines.add(lines[i]);
      }
    } else if (_lines.last.isEmpty) {
      _lines.last = text;
    } else {
      _lines.last += text;
    }
  }

  /// Adjust [offset] by the current length of this [TextPiece].
  int _adjustSelection(int offset) {
    for (var line in _lines) {
      offset += line.length;
    }

    return offset;
  }

  void _formatSelection(CodeWriter writer) {
    if (_selectionStart case var start?) {
      writer.startSelection(start);
    }

    if (_selectionEnd case var end?) {
      writer.endSelection(end);
    }
  }

  void _formatLines(CodeWriter writer, {required bool soft}) {
    /// Allow a multiline string or comment to be treated like a headline when
    /// the right-hand side of an assignment or named argument, like:
    ///
    ///     variable = """
    ///         some string
    ///         """;
    if (_lines.length > 1) writer.setShapeMode(ShapeMode.beforeHeadline);

    writer.write(_lines[0], soft: soft);

    if (_lines.length > 1) writer.setShapeMode(ShapeMode.afterHeadline);

    for (var i = 1; i < _lines.length; i++) {
      if (this case CodePiece(_lineEndings: var endings?)) {
        writer.writeLiteralNewline(endings[i - 1]);
      } else {
        writer.newline(flushLeft: true);
      }
      writer.write(_lines[i], soft: soft);
    }
  }

  @override
  bool calculateContainsHardNewline() => _lines.length > 1;

  @override
  int calculateTotalCharacters() {
    // Since soft text might not force an overflowing piece to split, we don't
    // include it in the calculation to preemptively split pieces. Otherwise,
    // the optimization might conseratively split more than the solver would
    // for a solution that does overflow.
    if (isSoft) return 0;

    var total = 0;

    for (var line in _lines) {
      total += line.length;
    }

    return total;
  }

  @override
  String toString() => '`${_lines.join('¬')}`';
}

/// [TextPiece] for non-comment source code that may have comments attached to
/// it.
final class CodePiece extends TextPiece {
  /// Original line endings for a multiline string token.
  List<String>? _lineEndings;

  /// Pieces for any comments that appear immediately before this code.
  final List<Piece> _leadingComments;

  /// Pieces for any comments that hang off the same line as this code.
  final List<Piece> _hangingComments = [];

  new(this._leadingComments, {required super.soft});

  void addHangingComment(Piece comment) {
    _hangingComments.add(comment);
  }

  @override
  void format(CodeWriter writer, State state) {
    _formatSelection(writer);

    if (_leadingComments.isNotEmpty) {
      // Always put leading comments on a new line.
      writer.newline();

      for (var comment in _leadingComments) {
        writer.format(comment);
      }
    }

    _formatLines(writer, soft: isSoft);

    for (var comment in _hangingComments) {
      writer.space();
      writer.format(comment);
    }
  }

  @override
  void forEachChild(void Function(Piece piece) callback) {
    _leadingComments.forEach(callback);
    _hangingComments.forEach(callback);
  }
}

/// A [TextPiece] for a source code comment and the whitespace after it, if any.
final class CommentPiece extends TextPiece {
  /// Whitespace at the end of the comment.
  final Whitespace _trailingWhitespace;

  new(this._trailingWhitespace, {required super.soft});

  @override
  void format(CodeWriter writer, State state) {
    _formatSelection(writer);
    _formatLines(writer, soft: true);
    writer.whitespace(_trailingWhitespace);
  }

  @override
  bool calculateContainsHardNewline() =>
      _trailingWhitespace.hasNewline || super.calculateContainsHardNewline();

  @override
  void forEachChild(void Function(Piece piece) callback) {}
}

/// A piece for the special `// dart format off` and `// dart format on`
/// comments that are used to opt a region of code out of being formatted.
final class EnableFormattingCommentPiece extends CommentPiece {
  /// Whether this comment disables formatting (`format off`) or re-enables it
  /// (`format on`).
  final bool _enabled;

  /// The number of code points from the beginning of the unformatted source
  /// where the unformatted code should begin or end.
  ///
  /// If this piece is for `// dart format off`, then the offset is just past
  /// the `off`. If this piece is for `// dart format on`, it points to just
  /// before `//`.
  final int _sourceOffset;

  new(
    this._sourceOffset,
    super._trailingWhitespace, {
    required super.soft,
    required bool enable,
  }) : _enabled = enable;

  @override
  void format(CodeWriter writer, State state) {
    super.format(writer, state);
    writer.setFormattingEnabled(_enabled, _sourceOffset);
  }
}

/// A piece that writes a single space.
final class SpacePiece extends Piece {
  @override
  void forEachChild(void Function(Piece piece) callback) {}

  @override
  void format(CodeWriter writer, State state) {
    writer.space();
  }

  @override
  bool calculateContainsHardNewline() => false;

  @override
  int calculateTotalCharacters() => 1;
}

/// A piece that writes a single newline.
final class NewlinePiece extends Piece {
  @override
  void forEachChild(void Function(Piece piece) callback) {}

  @override
  void format(CodeWriter writer, State state) {
    writer.newline();
  }

  @override
  bool calculateContainsHardNewline() => true;

  @override
  int calculateTotalCharacters() => 0;
}
