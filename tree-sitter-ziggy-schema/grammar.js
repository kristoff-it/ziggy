/* eslint-disable 80001 */
/* eslint-disable arrow-parens */
/* eslint-disable camelcase */
/* eslint-disable-next-line spaced-comment */
/// <reference types="tree-sitter-cli/dsl"/>
//@ts-check

module.exports = grammar({
  name: "ziggy_schema",

  extras: (_) => [/\s/],
  word: ($) => $.identifier,

  rules: {
    schema: ($) =>
      seq(
        optional($.doc_comment),
        seq("$", "=", field("root", $.expr)),
        repeat(choice($.struct, $.union)),
      ),

    expr: ($) =>
      seq(
        repeat(choice("[]", "{:}", "?")),
        choice("bytes", "int", "float", "bool", "any", $.identifier),
      ),

    identifier: (_) => {
      const identifier_start = /[a-zA-Z_]/;
      const identifier_part = choice(identifier_start, /[0-9]/);
      return token(seq(identifier_start, repeat(identifier_part)));
    },

    struct: ($) =>
      seq(
        field("docs", optional($.doc_comment)),
        "struct",
        field("name", $.identifier),
        "{",
        commaSep($.struct_field),
        repeat(choice($.struct, $.union)),
        "}",
      ),

    union: ($) =>
      seq(
        field("docs", optional($.doc_comment)),
        "union",
        field("name", $.identifier),
        "{",
        commaSep($.union_field),
        repeat(choice($.struct, $.union)),
        "}",
      ),

    struct_field: ($) =>
      seq(
        field("docs", optional($.doc_comment)),
        field("key", $.identifier),
        ":",
        field("value", $.expr),
        optional(seq("=", field("default", $._default))),
      ),

    union_field: ($) =>
      seq(
        field("docs", optional($.doc_comment)),
        field("key", $.identifier),
        optional(seq(":", field("value", $.expr))),
      ),

    doc_comment: (_) => repeat1(token(seq("///", /.*/))),

    // Default values, same syntax as in Ziggy Documents.
    _default: ($) =>
      choice(
        $.list,
        $.enum,
        $.union_value,
        $.string,
        $.line_string,
        $.number,
        $.true,
        $.false,
        $.null,
      ),

    list: ($) => seq("[", commaSep($._default), "]"),
    union_value: ($) => seq($.enum, token.immediate("("), $._default, ")"),
    enum: (_) => token(seq(".", /[a-zA-Z_][a-zA-Z0-9_]*/)),

    string: ($) =>
      seq('"', repeat(choice($.string_content, $.escape_sequence)), '"'),
    line_string: (_) => repeat1(token(seq("\\\\", /[^\n]*/))),
    string_content: (_) => token.immediate(prec(1, /[^\\"\n]+/)),
    escape_sequence: (_) =>
      token.immediate(
        seq("\\", /(\"|\\|\/|b|f|n|r|t|u[0-9a-fA-F]{4}|x[0-9a-fA-F]{2})/),
      ),

    number: (_) =>
      choice(
        "nan",
        "inf",
        "-inf",
        token(/-?0b[_01]+/),
        token(/-?0o[_0-7]+/),
        token(/-?0x[_0-9a-fA-F]+/),
        token(/-?[0-9][_0-9]*(\.[_0-9]+)?([eE][-+]?[0-9]+)?/),
      ),

    true: (_) => "true",
    false: (_) => "false",
    null: (_) => "null",
  },
});

/**
 * Creates a rule to optionally match one or more of the rules separated by a comma
 *
 * @param {RuleOrLiteral} rule
 *
 * @return {SeqRule}
 *
 */
function commaSep1(rule) {
  return seq(rule, repeat(seq(",", rule)), optional(","));
}

/**
 * Creates a rule to optionally match one or more of the rules separated by a comma
 *
 * @param {RuleOrLiteral} rule
 *
 * @return {Rule}
 *
 */
function commaSep(rule) {
  return optional(commaSep1(rule));
}
