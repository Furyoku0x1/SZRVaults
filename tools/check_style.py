#!/usr/bin/env python3
"""Check first-party Solidity ASTs and EIP-170/EIP-3860 bytecode limits after `forge build`."""
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]

PRODUCTION = {
    "HyperCoreOracle": 128,
    "IndexYieldVault": 512,
    "IndexYieldVaultFactory": 64,
    "IndexPoolAccumulationStrategy": 256,
    "CoreWriterAccumulationStrategy": 384,
}


def walk(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from walk(child)
    elif isinstance(value, list):
        for child in value:
            yield from walk(child)


def source_errors(path, source, ast):
    errors = []
    for line_number, line in enumerate(source.decode().splitlines(), 1):
        if len(line) > 100:
            errors.append(f"{path}:{line_number}: exceeds 100 columns")
        if "\t" in line:
            errors.append(f"{path}:{line_number}: tab indentation")
    check_lines = {}
    for node in walk(ast):
        kind = node.get("nodeType")
        is_check = kind == "IfStatement"
        if kind == "FunctionCall":
            is_check = node.get("expression", {}).get("name") in ("require", "assert")
        if is_check and "src" in node:
            offset = int(node["src"].split(":")[0])
            line = source.count(b"\n", 0, offset) + 1
            check_lines[line] = check_lines.get(line, 0) + 1
        if kind == "FunctionDefinition":
            start, length, _ = map(int, node["src"].split(":"))
            body = source[start:start + length]
            lines = body.count(b"\n") + 1
            if lines >= 70:
                errors.append(
                    f"{path}:{node.get('name') or node['kind']}: {lines} lines; require <70"
                )
            nested = list(walk(node.get("body")))
            if any(
                n.get("nodeType") in ("FunctionDefinition", "YulFunctionDefinition")
                for n in nested
            ):
                errors.append(f"{path}: nested function definition")
        if kind == "IfStatement":
            condition = node["condition"]
            combined = any(n.get("operator") in ("&&", "||") for n in walk(condition))
            if combined:
                errors.append(f"{path}: combine neither validation nor branch conditions")
        if kind == "ExpressionStatement":
            expression = node.get("expression", {})
            called = expression.get("expression", {}).get("name")
            if called not in ("require", "assert"):
                continue
            if any(n.get("operator") in ("&&", "||") for n in walk(expression)):
                errors.append(f"{path}: combined require/assert checks")
    for line, count in check_lines.items():
        if count > 1:
            errors.append(f"{path}:{line}: one independent check per physical line")
    return errors


def recursion_errors(asts):
    functions = {
        n["id"]: n
        for ast in asts
        for n in walk(ast)
        if n.get("nodeType") == "FunctionDefinition"
    }
    graph = {}
    for function_id, function in functions.items():
        targets = set()
        for node in walk(function.get("body")):
            if node.get("nodeType") != "FunctionCall":
                continue
            target = node.get("expression", {}).get("referencedDeclaration")
            if target in functions:
                targets.add(target)
        graph[function_id] = targets

    return [
        f"recursive call chain: {functions[key].get('name')}"
        for key in graph
        if has_cycle(graph, key, set())
    ]


def has_cycle(graph, current, trail):
    if current in trail:
        return True
    return any(has_cycle(graph, child, trail | {current}) for child in graph[current])


def bytecode_sizes():
    errors = []
    for name, arguments in PRODUCTION.items():
        file, _, contract = name.rpartition(":")
        contract = contract or name
        path = ROOT / "out" / (file or f"{contract}.sol") / f"{contract}.json"
        if not path.exists():
            errors.append(f"{name}: missing build artifact at {path}")
            continue
        artifact = json.loads(path.read_text())
        runtime = len(artifact["deployedBytecode"]["object"].removeprefix("0x")) // 2
        initcode = len(artifact["bytecode"]["object"].removeprefix("0x")) // 2
        print(
            f"{name}: runtime={runtime}/24576, "
            f"initcode+args<={initcode + arguments}/49152 bytes"
        )
        if runtime > 24576:
            errors.append(f"{name}: exceeds EIP-170")
        if initcode + arguments > 49152:
            errors.append(f"{name}: exceeds EIP-3860 with bounded constructor arguments")
        if artifact["metadata"]["settings"].get("viaIR", False):
            errors.append(f"{name}: compiled with viaIR")
    return errors


def main():
    config = json.loads(subprocess.check_output(["forge", "config", "--json"], cwd=ROOT))
    errors = ["via_ir must be false"] if config["via_ir"] else []
    asts = {}
    for artifact_path in (ROOT / "out").glob("*/*.json"):
        artifact = json.loads(artifact_path.read_text())
        ast = artifact.get("ast")
        if not ast:
            continue
        path = ast["absolutePath"]
        if not path.startswith(("src/", "test/", "script/")):
            continue
        asts[path] = ast
    paths = sorted(
        p.relative_to(ROOT).as_posix()
        for folder in ("src", "test", "script")
        for p in (ROOT / folder).rglob("*.sol")
    )
    for path in paths:
        if path not in asts:
            errors.append(f"{path}: missing AST; run forge build --ast")
            continue
        errors.extend(source_errors(path, (ROOT / path).read_bytes(), asts[path]))
    errors.extend(recursion_errors(asts.values()))
    errors.extend(bytecode_sizes())
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    functions = [
        n
        for ast in asts.values()
        for n in walk(ast)
        if n.get("nodeType") == "FunctionDefinition"
    ]
    print(f"PASS: {len(paths)} first-party files, {len(functions)} functions, no recursion, no IR")
    return 0


if __name__ == "__main__":
    sys.exit(main())
