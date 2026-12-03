"""Read a unittest node and marker from source without importing the test."""

import ast
import io
import json
import re
import sys
import tokenize
from pathlib import Path


def inspect(file, qualified_name, requirement):
    raw = Path(file).read_bytes()
    tree = ast.parse(raw, filename=file)
    class_name, method = qualified_name.split('.')
    classes = [node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == class_name]
    found = False
    if len(classes) == 1:
        cls = classes[0]
        is_test_case = (len(cls.bases) == 1 and isinstance(cls.bases[0], ast.Attribute)
                        and isinstance(cls.bases[0].value, ast.Name)
                        and cls.bases[0].value.id == 'unittest' and cls.bases[0].attr == 'TestCase')
        methods = [node for node in cls.body if isinstance(node, ast.FunctionDef) and node.name == method]
        found = is_test_case and len(methods) == 1
    marker = re.compile(r'#[ \t]*fork-requirement:[ \t]*' + re.escape(requirement) + r'[ \t]*')
    has_marker = any(token.type == tokenize.COMMENT and marker.fullmatch(token.string)
                     and not token.line[:token.start[1]].strip()
                     for token in tokenize.tokenize(io.BytesIO(raw).readline))
    return dict(Found=found, HasMarker=has_marker)


try:
    print(json.dumps(inspect(*sys.argv[1:])))
except (SyntaxError, tokenize.TokenError, UnicodeError, ValueError):
    print(json.dumps(dict(Found=False, HasMarker=False)))
