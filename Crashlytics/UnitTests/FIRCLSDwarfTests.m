// Copyright 2019 Google
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#import <XCTest/XCTest.h>

#include "Crashlytics/third_party/libunwind/dwarf.h"

#import "Crashlytics/Shared/FIRCLSMachO/FIRCLSMachO.h"

#include "Crashlytics/Crashlytics/Components/FIRCLSContext.h"
#include "Crashlytics/Crashlytics/Components/FIRCLSGlobals.h"
#include "Crashlytics/Crashlytics/Helpers/FIRCLSDefines.h"
#include "Crashlytics/Crashlytics/Unwind/Dwarf/FIRCLSDataParsing.h"
#include "Crashlytics/Crashlytics/Unwind/Dwarf/FIRCLSDwarfUnwind.h"
#include "Crashlytics/Crashlytics/Unwind/FIRCLSUnwind_arch.h"

@interface FIRCLSDwarfTests : XCTestCase

@end

@implementation FIRCLSDwarfTests

- (void)setUp {
  [super setUp];

  _firclsContext.readonly = calloc(1, sizeof(FIRCLSReadOnlyContext));
  _firclsContext.readonly->logPath = "/tmp/test.log";
}

- (void)tearDown {
  [super tearDown];
}

- (NSString*)resourcePath {
#if SWIFT_PACKAGE
  NSBundle* bundle = SWIFTPM_MODULE_BUNDLE;
  return [bundle.resourcePath stringByAppendingPathComponent:@"Data"];
#else
  NSBundle* bundle = [NSBundle bundleForClass:[self class]];
  return bundle.resourcePath;
#endif
}

- (NSString*)pathForResource:(NSString*)name {
  return [[self resourcePath] stringByAppendingPathComponent:name];
}

#if CLS_DWARF_UNWINDING_SUPPORTED
#if CLS_CPU_X86_64

- (void)testParseDwarfUnwindInfoForobjc_msgSend_x86_64_1093 {
  NSString* dylibPath = [self pathForResource:@"10.9.3_libobjc.A.dylib"];

  struct FIRCLSMachOFile file;

  XCTAssertTrue(FIRCLSMachOFileInitWithPath(&file, [dylibPath fileSystemRepresentation]), @"");

  struct FIRCLSMachOSlice slice = FIRCLSMachOFileSliceWithArchitectureName(&file, "x86_64");

  FIRCLSMachOSection section;
  const void* ehFrame = NULL;

  FIRCLSMachOSliceInitSectionByName(&slice, SEG_TEXT, "__eh_frame", &section);

  // This computation is a little funny. Because we've just opened this dylib as a file,
  // the "slide" is really wherever the file ended up being mapped in memory.
  ehFrame = (void*)(section.addr + (uintptr_t)slice.startAddress);

  XCTAssertTrue(ehFrame != NULL, @"");

  FIRCLSDwarfCFIRecord record;

  // hard-code to the FDE offset for objc_msgSend
  XCTAssertTrue(FIRCLSDwarfParseCFIFromFDERecordOffset(&record, ehFrame, 0x00001a48), @"");

  // check the CIE record
  XCTAssertEqual(record.cie.length, 28, @"");
  XCTAssertEqual(record.cie.version, 3, @"");
  XCTAssertEqual(record.cie.ehData, 0, @"");
  XCTAssertEqualObjects([NSString stringWithUTF8String:record.cie.augmentation], @"zPR", @"");
  XCTAssertEqual(record.cie.pointerEncoding, DW_EH_PE_absptr | DW_EH_PE_pcrel, @"");
  XCTAssertEqual(record.cie.lsdaEncoding, DW_EH_PE_absptr, @"");
  XCTAssertEqual(record.cie.personalityEncoding,
                 DW_EH_PE_indirect | DW_EH_PE_pcrel | DW_EH_PE_sdata4, @"");
  XCTAssertEqual(record.cie.codeAlignFactor, 1, @"");
  XCTAssertEqual(record.cie.dataAlignFactor, -8, @"");
  XCTAssertEqual(record.cie.returnAddressRegister, 16, @"");
  XCTAssertEqual(record.cie.signalFrame, false, @"");
  XCTAssertTrue(FIRCLSDwarfCIEHasAugmentationData(&record.cie), @"");

  // check the FDE record
  XCTAssertEqual(record.fde.length, 44, @"");
  XCTAssertEqual(record.fde.cieOffset, 68, @"");
  XCTAssertEqual(record.fde.startAddress, (uintptr_t)slice.startAddress + 0x5080, @"");
  XCTAssertEqual(record.fde.rangeSize, 0x124, @"");

  FIRCLSMachOFileDestroy(&file);
}

#endif

- (void)testParseFDERecordRejectsLengthShorterThanHeader {
  // Build a minimal CIE followed by an FDE whose declared length is smaller than
  // the fields the header actually carries. Without the bounds check, parsing the
  // FDE header advances the cursor past the record end, so instructions.length is
  // computed as a wrapped (uint32_t)(endAddress - ptr) of roughly 4 GB, which
  // FIRCLSDwarfInstructionsEnumerate would then walk out of bounds.
  uint8_t buffer[256];
  memset(buffer, 0, sizeof(buffer));

  // CIE at offset 0.
  uint32_t cieLength = 9;
  memcpy(buffer + 0, &cieLength, sizeof(cieLength));  // length (bytes after this field)
  // bytes 4-7 are the CIE id, left as 0.
  buffer[8] = 1;      // version
  buffer[9] = 0x00;   // empty augmentation string
  buffer[10] = 0x01;  // code alignment factor
  buffer[11] = 0x01;  // data alignment factor
  buffer[12] = 0x10;  // return address register

  // FDE at offset 32.
  const size_t fdeOffset = 32;
  uint32_t fdeLength = 8;   // shorter than the 20 bytes of header that follow
  uint32_t cieOffset = 36;  // points back to the CIE at offset 0
  uint64_t startAddress = 0x1000;
  uint64_t rangeSize = 0x100;
  memcpy(buffer + fdeOffset + 0, &fdeLength, sizeof(fdeLength));
  memcpy(buffer + fdeOffset + 4, &cieOffset, sizeof(cieOffset));
  memcpy(buffer + fdeOffset + 8, &startAddress, sizeof(startAddress));
  memcpy(buffer + fdeOffset + 16, &rangeSize, sizeof(rangeSize));

  FIRCLSDwarfCFIRecord record;
  memset(&record, 0, sizeof(record));

  XCTAssertFalse(FIRCLSDwarfParseCFIFromFDERecord(&record, buffer + fdeOffset),
                 @"An FDE whose length is shorter than its header must be rejected");
}

- (void)testParseFDERecordRejectsOverflowingAugmentationLength {
  // Build a CIE that advertises augmentation data ('z') followed by an FDE whose
  // augmentation length is large enough to wrap the instruction cursor when added
  // to it. Without the bounds check, ptr += augmentationLength overflows back below
  // endAddress, so the record is accepted with a bogus instructions.length.
  uint8_t buffer[256];
  memset(buffer, 0, sizeof(buffer));

  // CIE at offset 0, with a "z" augmentation string so the FDE carries an
  // augmentation length.
  uint32_t cieLength = 11;
  memcpy(buffer + 0, &cieLength, sizeof(cieLength));  // length (bytes after this field)
  // bytes 4-7 are the CIE id, left as 0.
  buffer[8] = 1;      // version
  buffer[9] = 'z';    // augmentation string with augmentation data
  buffer[10] = 0x00;  // augmentation string terminator
  buffer[11] = 0x01;  // code alignment factor
  buffer[12] = 0x01;  // data alignment factor
  buffer[13] = 0x10;  // return address register
  buffer[14] = 0x00;  // CIE augmentation data length

  // FDE at offset 32.
  const size_t fdeOffset = 32;
  uint32_t fdeLength = 30;  // cieOffset(4) + startAddress(8) + rangeSize(8) + aug length(10)
  uint32_t cieOffset = 36;  // points back to the CIE at offset 0
  uint64_t startAddress = 0x1000;
  uint64_t rangeSize = 0x100;
  memcpy(buffer + fdeOffset + 0, &fdeLength, sizeof(fdeLength));
  memcpy(buffer + fdeOffset + 4, &cieOffset, sizeof(cieOffset));
  memcpy(buffer + fdeOffset + 8, &startAddress, sizeof(startAddress));
  memcpy(buffer + fdeOffset + 16, &rangeSize, sizeof(rangeSize));
  // Augmentation length as ULEB128 for 0xfffffffffffffff0, large enough to wrap ptr.
  uint8_t augLength[] = {0xf0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01};
  memcpy(buffer + fdeOffset + 24, augLength, sizeof(augLength));

  FIRCLSDwarfCFIRecord record;
  memset(&record, 0, sizeof(record));

  XCTAssertFalse(FIRCLSDwarfParseCFIFromFDERecord(&record, buffer + fdeOffset),
                 @"An FDE whose augmentation length overruns the record must be rejected");
}

- (void)testGetSavedRegisterWithInvalidValues {
  FIRCLSThreadContext registers = {0};
  const FIRCLSDwarfRegister dRegister = {FIRCLSDwarfRegisterUnused, 0};

  XCTAssertEqual(FIRCLSDwarfGetSavedRegister(NULL, 0, dRegister), 0, @"");
  XCTAssertEqual(FIRCLSDwarfGetSavedRegister(&registers, 0, dRegister), 0, @"");
}

- (void)testGetSavedRegisterWithInCFA {
  uintptr_t memoryBuffer[2] = {45, 46};
  FIRCLSThreadContext registers = {0};
  const FIRCLSDwarfRegister dRegister = {FIRCLSDwarfRegisterInCFA, sizeof(uintptr_t)};

  // this should compute *(memoryBuffer + sizeof(uintptr_t)) = 46
  XCTAssertEqual(FIRCLSDwarfGetSavedRegister(&registers, (uintptr_t)memoryBuffer, dRegister), 46,
                 @"");
}

- (void)testRegisterStructureSizingAndMaxValues {
  FIRCLSDwarfState state;

  XCTAssertEqual(sizeof(state.registers) / sizeof(FIRCLSDwarfRegister),
                 CLS_DWARF_MAX_REGISTER_NUM + 1,
                 @"Number of DWARF register values needs to match the max register size for the "
                 @"architecture, plus one");

  XCTAssertTrue(CLS_DWARF_MAX_REGISTER_NUM > 1);
  XCTAssertTrue(CLS_DWARF_INVALID_REGISTER_NUM > CLS_DWARF_MAX_REGISTER_NUM);
}

- (void)testAssignReturnRegisterNumber {
  FIRCLSDwarfState state;
  FIRCLSThreadContext inputRegisters;
  FIRCLSThreadContext outputRegisters;

  memset(&state, 0, sizeof(FIRCLSDwarfState));
  memset(&inputRegisters, 0, sizeof(FIRCLSThreadContext));
  memset(&outputRegisters, 0, sizeof(FIRCLSThreadContext));

  uintptr_t cfaRegister = 42;  // doesn't matter for this test

  // set the return register to live inside another reg, just for convenience
  state.registers[CLS_DWARF_REG_RETURN].location = FIRCLSDwarfRegisterInRegister;

  // Setup our arch-specific values. Be careful not to use the 0 register enum value
  // because that can artificially pass.
#if CLS_CPU_X86_64
  state.registers[CLS_DWARF_REG_RETURN].value = CLS_DWARF_X86_64_RDX;
  FIRCLSDwarfUnwindSetRegisterValue(&inputRegisters, CLS_DWARF_X86_64_RDX, 777);
#elif CLS_CPU_I386
  state.registers[CLS_DWARF_REG_RETURN].value = CLS_DWARF_X86_ECX;
  FIRCLSDwarfUnwindSetRegisterValue(&inputRegisters, CLS_DWARF_X86_ECX, 777);
#elif CLS_CPU_ARM64
  state.registers[CLS_DWARF_REG_RETURN].value = CLS_DWARF_ARM64_X1;
  FIRCLSDwarfUnwindSetRegisterValue(&inputRegisters, CLS_DWARF_ARM64_X1, 777);
#endif

  XCTAssertTrue(
      FIRCLSDwarfUnwindAssignRegisters(&state, &inputRegisters, cfaRegister, &outputRegisters));

  XCTAssertEqual(FIRCLSDwarfUnwindGetRegisterValue(&outputRegisters, CLS_DWARF_REG_RETURN), 777);
}

- (void)testParseULEB128DecodesValueWiderThan28Bits {
  // ULEB128 of 0xFFFFFFFF needs 5 bytes; the fifth byte lands at shift 28, so
  // decoding the 0x7F chunk as a 32-bit int shifts past the sign bit.
  const uint8_t encoded[] = {0xFF, 0xFF, 0xFF, 0xFF, 0x0F};
  const void* cursor = encoded;

  XCTAssertEqual(FIRCLSParseULEB128AndAdvance(&cursor), 0xFFFFFFFFULL);
  XCTAssertEqual(cursor, (const void*)(encoded + sizeof(encoded)));
}

- (void)testParseLEB128DecodesLargeNegativeValue {
  // SLEB128 of -2^32; the sign-extension and the value chunks both shift past 32.
  const uint8_t encoded[] = {0x80, 0x80, 0x80, 0x80, 0x70};
  const void* cursor = encoded;

  XCTAssertEqual(FIRCLSParseLEB128AndAdvance(&cursor), -4294967296LL);
  XCTAssertEqual(cursor, (const void*)(encoded + sizeof(encoded)));
}

- (void)testParseULEB128DecodesFullWidthValue {
  // A 64-bit value can take ten bytes; the last one carries only bit 63.
  const uint8_t encoded[] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01};
  const void* cursor = encoded;

  XCTAssertEqual(FIRCLSParseULEB128AndAdvance(&cursor), UINT64_MAX);
  XCTAssertEqual(cursor, (const void*)(encoded + sizeof(encoded)));
}

- (void)testParseLEB128DecodesFullWidthValue {
  // SLEB128 of INT64_MIN, which also needs all ten bytes.
  const uint8_t encoded[] = {0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F};
  const void* cursor = encoded;

  XCTAssertEqual(FIRCLSParseLEB128AndAdvance(&cursor), INT64_MIN);
  XCTAssertEqual(cursor, (const void*)(encoded + sizeof(encoded)));
}

#endif

@end
