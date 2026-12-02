#!/usr/bin/env python3
"""Audit Inno Setup PascalScript registration evidence without running a PE.

The tool compares the source-level runtime contract with Rosette's bounded
guest-memory diagnostic. It deliberately does not guess an FRegProcs pointer or
treat a string occurrence as proof of registration.

Example:
  python3 tools/pe32_pascal_runtime_audit.py \
    --source-root /path/to/issrc \
    --trace .rosette/diagnostics/pe32-observed/<run>/runner.log \
    --report-dir .rosette/diagnostics/cats-installer/prelaunch
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys


EXPECTED_FILES = {
    "runtime": Path("Components/UniPs/Source/uPSRuntime.pas"),
    "utils": Path("Components/UniPs/Source/uPSUtils.pas"),
    # Inno Setup 5.x kept the declarations and runtime registration in these
    # separate units. Newer source trees moved registration into Setup.ScriptFunc.
    "legacy_table": Path("Projects/ScriptFunc.pas"),
    "legacy_register": Path("Projects/ScriptFunc_R.pas"),
    "modern_setup": Path("Projects/Src/Setup.ScriptFunc.pas"),
}


def source_files(source_root: Path) -> dict[str, Path]:
    resolved = {name: source_root / EXPECTED_FILES[name] for name in ("runtime", "utils")}
    if all((source_root / EXPECTED_FILES[name]).is_file() for name in ("legacy_table", "legacy_register")):
        resolved["script_table"] = source_root / EXPECTED_FILES["legacy_table"]
        resolved["script_register"] = source_root / EXPECTED_FILES["legacy_register"]
        resolved["layout"] = Path("Inno Setup 5.x split ScriptFunc tables")
    elif (source_root / EXPECTED_FILES["modern_setup"]).is_file():
        resolved["script_table"] = source_root / EXPECTED_FILES["modern_setup"]
        resolved["script_register"] = source_root / EXPECTED_FILES["modern_setup"]
        resolved["layout"] = Path("modern Setup.ScriptFunc unit")
    else:
        missing = [str(source_root / EXPECTED_FILES[name]) for name in ("legacy_table", "legacy_register", "modern_setup")]
        raise FileNotFoundError("no supported Inno Setup ScriptFunc source layout; expected one of: " + ", ".join(missing))
    return resolved


def source_contract(source_root: Path) -> dict[str, bool]:
    paths = source_files(source_root)
    runtime = paths["runtime"].read_text(errors="replace")
    utils = paths["utils"].read_text(errors="replace")
    script_table = paths["script_table"].read_text(errors="replace")
    script_register = paths["script_register"].read_text(errors="replace")
    proc_record = re.search(r"TProcRec\s*=\s*record(.*?)\bend;", runtime, re.I | re.S)
    proc_fields = proc_record.group(1) if proc_record else ""
    exec_class = re.search(r"TPSExec\s*=\s*class\(TObject\)(.*?)(?=^\s*end;)", runtime, re.I | re.S | re.M)
    exec_fields = exec_class.group(1) if exec_class else ""
    list_record = re.search(r"TPSList\s*=\s*class\(TObject\)(.*?)\bend;", utils, re.I | re.S)
    list_fields = list_record.group(1) if list_record else ""
    register_body = re.search(r"function\s+TPSExec\.RegisterFunctionName\b(.*?)(?=function\s+TPSExec\.LoadData)", runtime, re.I | re.S)
    register = register_body.group(1) if register_body else ""
    lookup_body = re.search(r"function\s+LookupProc\b(.*?)(?=function\s+TPSExec\.ImportProc)", runtime, re.I | re.S)
    lookup = lookup_body.group(1) if lookup_body else ""
    import_body = re.search(r"function\s+TPSExec\.ImportProc\b(.*?)(?=function\s+TPSExec\.RegisterFunctionName)", runtime, re.I | re.S)
    importer = import_body.group(1) if import_body else ""
    setup_register_matches = list(re.finditer(r"procedure\s+ScriptFuncLibraryRegister_R\b", script_register, re.I))
    setup_register = None
    if setup_register_matches:
        definition = setup_register_matches[-1]
        next_procedure = re.search(r"(?=^procedure[ \t]+)", script_register[definition.end() :], re.I | re.M)
        setup_end = definition.end() + next_procedure.start() if next_procedure else len(script_register)
        setup_register = script_register[definition.start() : setup_end]
    setup_body = setup_register if setup_register else script_register
    target_declared = bool(
        re.search(r"function\s+RegQueryStringValue\s*\(", script_table, re.I)
        or re.search(r"RegisterScriptFunc\s*\(\s*'REGQUERYSTRINGVALUE'", script_register, re.I)
    )
    if paths["layout"].name.startswith("Inno Setup 5"):
        setup_connects_table = (
            "RegisterFunctionTable(CmnFunc2Table, @CmnFunc2Proc)" in setup_body
            and "CmnFunc2Table" in script_table
            and target_declared
        )
    else:
        setup_connects_table = target_declared and "ScriptInterpreter.RegisterFunctionName(Name" in script_register

    tps_exec_field_order = (
        "FOnGetNVariant", "FOnSetNVariant", "FId", "FJumpFlag", "FCallCleanup", "FOnException",
        "FReturnAddressType", "FVariantType", "FVariantArrayType", "FAttributeTypes", "FExceptionStack",
        "FResources", "FExportedVars", "FTypes", "FProcs", "FGlobalVars", "FTempVars", "FStack",
        "FMainProc", "FStatus", "FCurrProc", "FData", "FDataLength", "FCurrentPosition", "FCurrStackBase",
        "FOnRunLine", "FSpecialProcList", "FRegProcs",
    )
    field_positions = [exec_fields.find(field) for field in tps_exec_field_order]
    return {
        "tprocrec_shortstring_before_hash": bool(re.search(r"Name\s*:\s*ShortString\s*;.*?Hash\s*:\s*Longint", proc_fields, re.I | re.S)),
        "tpslist_data_capacity_count_order": bool(re.search(r"FData\s*:\s*PPointerList\s*;.*?FCapacity\s*:\s*Cardinal\s*;.*?FCount\s*:\s*Cardinal", list_fields, re.I | re.S)),
        "tps_exec_fields_place_regprocs_last": bool(exec_class and all(pos >= 0 for pos in field_positions) and field_positions == sorted(field_positions)),
        "hash_is_rotate7_add_byte": bool(re.search(r"Result\s*:=\s*\(\(Result\s+shl\s+7\)\s+or\s+\(Result\s+shr\s+25\)\)\s*\+\s*Ord\(s\[I\]\)", utils, re.I)),
        "registration_uppercases_name": "FastUppercase(Name)" in register or "FastUpperCase(Name)" in register,
        "registration_hashes_and_appends": bool(re.search(r"p\^\.Hash\s*:=\s*MakeHash\(s\).*?FRegProcs\.Add\(p\)", register, re.I | re.S)),
        "lookup_checks_hash_and_exact_name": bool(re.search(r"p\^\.Hash\s*=\s*h\).*?p\^\.Name\s*=\s*Name", lookup, re.I | re.S)),
        "import_uses_registered_procedures": "LookupProc(FRegProcs, Name)" in importer,
        "setup_registers_target_function": target_declared,
        "setup_registration_calls_runtime_register": setup_connects_table,
    }


def trace_evidence(trace_text: str) -> dict[str, int | bool | None]:
    found = re.findall(
        r"PE32_SCRIPT_PROC_LIST candidate=0x[0-9A-Fa-f]+ vmt=0x[0-9A-Fa-f]+ "
        r"count=(\d+) capacity=(\d+) valid_records=(\d+)",
        trace_text,
    )
    values: tuple[int, int, int] | None = tuple(map(int, found[-1])) if found else None
    if values is None:
        return {
            "candidate_count": None,
            "candidate_capacity": None,
            "validated_records": None,
            "candidate_growth_plausible": None,
            "script_import_failed": "Cannot Import REGQUERYSTRINGVALUE" in trace_text,
            "trace_has_import_name_only": "PE32_SCRIPT_IMPORT_NAME name=REGQUERYSTRINGVALUE" in trace_text,
        }
    count, capacity, valid = values
    plausible = capacity >= 16 and (capacity - 16) % 32 == 0 and count <= capacity
    return {
        "candidate_count": count,
        "candidate_capacity": capacity,
        "validated_records": valid,
        "candidate_growth_plausible": plausible,
        "records_rejected_by_old_scanner": max(count - valid, 0),
        "script_import_failed": "Cannot Import REGQUERYSTRINGVALUE" in trace_text,
        "trace_has_import_name_only": "PE32_SCRIPT_IMPORT_NAME name=REGQUERYSTRINGVALUE" in trace_text,
    }


def build_report(source_root: Path, trace_path: Path, source_label: str | None = None) -> dict[str, object]:
    paths = source_files(source_root)
    contract = source_contract(source_root)
    trace = trace_evidence(trace_path.read_text(errors="replace"))
    return {
        "source_root": str(source_root),
        "source_layout": str(paths["layout"]),
        "source_label": source_label,
        "source_files": {name: str(path) for name, path in paths.items() if name != "layout"},
        "trace": str(trace_path),
        "contract_checks": contract,
        "contract_passed": sum(contract.values()),
        "contract_total": len(contract),
        "trace_evidence": trace,
        "interpretation": [
            "A PascalScript imported built-in is resolved by the guest TPSExec registry, not the Win32 DLL import table.",
            "Registration uppercases the function name and stores its MakeHash value; lookup compares both hash and exact name.",
            "The observed TPSList count/capacity can be structurally plausible while its identity as TPSExec.FRegProcs remains unproven; the runtime trace must validate the owner object's field graph.",
            "The earlier 77-of-291 scan cannot explain the missing function: it lacked per-record rejection reasons and did not prove the exact FRegProcs pointer.",
            "A string occurrence in guest memory is not proof of a registered procedure. Do not fabricate or bypass the registration entry.",
        ],
        "next_runtime_evidence_needed": [
            "Reach the PascalScript ImportProc failure boundary after supplying the setup's recorded /SL5 bootstrap argument and sidecar files.",
            "Then resolve the exact FRegProcs field from the live TPSExec object and report per-record pointer, name, and hash outcomes.",
            "Record whether REGQUERYSTRINGVALUE is absent, present with a mismatched hash, or present and rejected by a different comparison.",
        ],
    }


def render_markdown(report: dict[str, object]) -> str:
    checks = report["contract_checks"]
    evidence = report["trace_evidence"]
    assert isinstance(checks, dict) and isinstance(evidence, dict)
    lines = [
        "# PE32 PascalScript registration audit",
        "",
        f"- Source tree: `{report['source_root']}`",
        f"- Source layout: `{report['source_layout']}`",
        f"- Source label: `{report['source_label'] or 'not supplied'}`",
        f"- Runtime trace: `{report['trace']}`",
        f"- Source contract: {report['contract_passed']}/{report['contract_total']} checks matched",
        f"- Candidate list count/capacity: `{evidence.get('candidate_count')}/{evidence.get('candidate_capacity')}`",
        f"- Candidate entries accepted by the previous diagnostic: `{evidence.get('validated_records')}`",
        f"- Candidate capacity growth plausible: `{evidence.get('candidate_growth_plausible')}`",
        f"- Target import failed: `{evidence.get('script_import_failed')}`",
        "",
        "## Source-level contract",
        "",
    ]
    lines.extend(f"- {'PASS' if passed else 'MISSING'} — `{name}`" for name, passed in checks.items())
    lines.extend(["", "## Interpretation", ""])
    lines.extend(f"- {item}" for item in report["interpretation"])
    lines.extend(["", "## Evidence required from the next run", ""])
    lines.extend(f"- {item}" for item in report["next_runtime_evidence_needed"])
    lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", required=True, type=Path)
    parser.add_argument("--source-label", help="version/tag/commit label used to identify the audited source tree")
    parser.add_argument("--trace", required=True, type=Path)
    parser.add_argument("--report-dir", type=Path)
    args = parser.parse_args(argv)
    try:
        source_files(args.source_root)
    except FileNotFoundError as error:
        print(str(error), file=sys.stderr)
        return 2
    if not args.trace.is_file():
        print(f"trace not found: {args.trace}", file=sys.stderr)
        return 2
    report = build_report(args.source_root, args.trace, args.source_label)
    markdown = render_markdown(report)
    if args.report_dir:
        args.report_dir.mkdir(parents=True, exist_ok=True)
        (args.report_dir / "pascal-runtime-audit.json").write_text(json.dumps(report, indent=2) + "\n")
        (args.report_dir / "pascal-runtime-audit.md").write_text(markdown)
    print(markdown, end="")
    return 0 if report["contract_passed"] == report["contract_total"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
