#!/usr/bin/env python3
"""Offline tests for the source-backed PascalScript runtime audit."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from pe32_pascal_runtime_audit import EXPECTED_FILES, source_contract, trace_evidence


class PascalRuntimeAuditTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        for name in ("runtime", "utils", "legacy_table", "legacy_register"):
            relative = EXPECTED_FILES[name]
            (self.root / relative).parent.mkdir(parents=True, exist_ok=True)
        (self.root / EXPECTED_FILES["runtime"]).write_text(
            """
TProcRec = record
  Name: ShortString;
  Hash: Longint;
  ProcPtr: Pointer;
  FreeProc: Pointer;
  Ext1, Ext2: Pointer;
end;
function LookupProc(List: TPSList; const Name: ShortString): PProcRec;
begin
  if (p^.Hash = h) and (p^.Name = Name) then begin Result := p; exit; end;
end;
function TPSExec.ImportProc(const Name: ShortString): Boolean;
begin
  u := LookupProc(FRegProcs, Name);
end;
TPSExec = class(TObject)
  FOnGetNVariant: Pointer;
  FOnSetNVariant: Pointer;
  FId: Pointer;
  FJumpFlag: Boolean;
  FCallCleanup: Boolean;
  FOnException: Pointer;
  FReturnAddressType: Pointer;
  FVariantType: Pointer;
  FVariantArrayType: Pointer;
  FAttributeTypes: Pointer;
  FExceptionStack: Pointer;
  FResources: Pointer;
  FExportedVars: Pointer;
  FTypes: Pointer;
  FProcs: Pointer;
  FGlobalVars: Pointer;
  FTempVars: Pointer;
  FStack: Pointer;
  FMainProc: Cardinal;
  FStatus: Byte;
  FCurrProc: Pointer;
  FData: Pointer;
  FDataLength: Cardinal;
  FCurrentPosition: Cardinal;
  FCurrStackBase: Cardinal;
  FOnRunLine: Pointer;
  FSpecialProcList: Pointer;
  FRegProcs: Pointer;
end;
function TPSExec.RegisterFunctionName(const Name: tbtString): PProcRec;
begin
  s := FastUppercase(Name);
  p^.Hash := MakeHash(s);
  FRegProcs.Add(p);
end;
function TPSExec.LoadData(const s: tbtString): Boolean;
"""
        )
        (self.root / EXPECTED_FILES["utils"]).write_text(
            """
function MakeHash(const s: TbtString): Longint;
begin
  Result := ((Result shl 7) or (Result shr 25)) + Ord(s[I]);
end;
function GRFW(var s: TbtString): TbtString;
type
  TPSList = class(TObject)
  protected
    FData: PPointerList;
    FCapacity: Cardinal;
    FCount: Cardinal;
  end;
"""
        )
        (self.root / EXPECTED_FILES["legacy_table"]).write_text(
            """
const
  CmnFunc2Table: array of AnsiString = (
    'function RegQueryStringValue(const RootKey: Integer; const SubKeyName, ValueName: String; var ResultStr: String): Boolean;'
  );
"""
        )
        (self.root / EXPECTED_FILES["legacy_register"]).write_text(
            """
procedure ScriptFuncLibraryRegister_R(ScriptInterpreter: TPSExec);
begin
  RegisterFunctionTable(CmnFunc2Table, @CmnFunc2Proc);
end;
procedure ScriptFuncLibraryRegister_C;
"""
        )

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_source_contract_checks_match_expected_runtime_semantics(self) -> None:
        checks = source_contract(self.root)
        self.assertEqual(10, len(checks))
        self.assertTrue(all(checks.values()), checks)

    def test_modern_setup_scriptfunc_layout_is_also_supported(self) -> None:
        (self.root / EXPECTED_FILES["legacy_table"]).unlink()
        (self.root / EXPECTED_FILES["legacy_register"]).unlink()
        modern = self.root / EXPECTED_FILES["modern_setup"]
        modern.parent.mkdir(parents=True, exist_ok=True)
        modern.write_text(
            """
procedure ScriptFuncLibraryRegister_R(ScriptInterpreter: TPSExec);
begin
  RegisterScriptFunc('REGQUERYSTRINGVALUE', callback);
  ScriptInterpreter.RegisterFunctionName(Name, ScriptFuncPSProc, nil, nil);
end;
"""
        )
        checks = source_contract(self.root)
        self.assertTrue(all(checks.values()), checks)

    def test_trace_parser_retains_count_capacity_and_rejection_gap(self) -> None:
        evidence = trace_evidence(
            "PE32_SCRIPT_PROC_LIST candidate=0x1000 vmt=0x2000 count=291 capacity=304 valid_records=77\n"
            "Cannot Import REGQUERYSTRINGVALUE"
        )
        self.assertEqual(291, evidence["candidate_count"])
        self.assertEqual(304, evidence["candidate_capacity"])
        self.assertEqual(214, evidence["records_rejected_by_old_scanner"])
        self.assertTrue(evidence["candidate_growth_plausible"])
        self.assertTrue(evidence["script_import_failed"])


if __name__ == "__main__":
    unittest.main()
