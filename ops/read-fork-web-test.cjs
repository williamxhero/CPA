'use strict';

// Static syntax only: never import the mapped file or create a TypeScript program.
const fs = require('node:fs');
const [parser, file, id, ...route] = process.argv.slice(2);
const ts = require(parser);
const source = ts.createSourceFile(file, fs.readFileSync(file, 'utf8'), ts.ScriptTarget.Latest);
if (source.parseDiagnostics.length) {
  console.log(JSON.stringify({ Found: false, HasMarker: false }));
  process.exitCode = 0;
} else {
  const marker = new RegExp(`^(?:/\\*\\s*fork-requirement:[ \\t]*${id}\\s*\\*/|//[ \\t]*fork-requirement:[ \\t]*${id}[ \\t]*)$`);
  const scanner = ts.createScanner(ts.ScriptTarget.Latest, false, source.languageVariant, source.text);
  let previousEnd = 0;
  let HasMarker = false;
  function scanTrivia(node) {
    if (HasMarker || ts.isJSDoc(node)) return;
    const children = node.getChildren(source);
    if (children.length) {
      children.forEach(scanTrivia);
      return;
    }
    // Only scan outside tokens. In particular, leading spaces and comment-like
    // text are part of a JSX text token, not a JavaScript trivia gap.
    const start = ts.isJsxText(node) ? node.pos : node.getStart(source);
    scanner.setTextPos(previousEnd);
    while (scanner.getTextPos() < start) {
      const kind = scanner.scan();
      if (scanner.getTextPos() > start || kind === ts.SyntaxKind.EndOfFileToken) break;
      if ((kind === ts.SyntaxKind.SingleLineCommentTrivia || kind === ts.SyntaxKind.MultiLineCommentTrivia) &&
          marker.test(scanner.getTokenText())) HasMarker = true;
    }
    previousEnd = node.end;
  }
  scanTrivia(source);

  function count(statements, depth) {
    let matches = 0;
    for (const statement of statements) {
      if (!ts.isExpressionStatement(statement) || !ts.isCallExpression(statement.expression)) continue;
      const call = statement.expression;
      let target = call.expression;
      let modifier;
      if (ts.isPropertyAccessExpression(target) && !target.questionDotToken) {
        modifier = target.name.text;
        target = target.expression;
      }
      if (call.questionDotToken || !ts.isIdentifier(target)) continue;
      const [name, body] = call.arguments;
      if (!name || !ts.isStringLiteral(name) || name.text !== route[depth] || name.getText(source).includes('\\')) continue;
      if (depth === route.length - 1) {
        if (['it', 'test'].includes(target.text) && [undefined, 'only', 'skip', 'todo'].includes(modifier) &&
            (modifier === 'todo' || (body && (ts.isArrowFunction(body) || ts.isFunctionExpression(body))))) matches++;
      } else if (target.text === 'describe' && [undefined, 'only', 'skip'].includes(modifier) && body &&
          (ts.isArrowFunction(body) || ts.isFunctionExpression(body)) && body.parameters.length === 0 && ts.isBlock(body.body)) {
        matches += count(body.body.statements, depth + 1);
      }
    }
    return matches;
  }
  console.log(JSON.stringify({ Found: count(source.statements, 0) === 1, HasMarker }));
}
