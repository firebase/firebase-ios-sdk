#ifndef FIRESTORE_CORE_TEST_UNIT_TESTUTIL_APP_TESTING_H_
#define FIRESTORE_CORE_TEST_UNIT_TESTUTIL_APP_TESTING_H_

#include <string>
#include <string_view>

#if __OBJC__
@class FIRApp;
@class FIROptions;

namespace firebase {
namespace firestore {
namespace testutil {

FIROptions *OptionsForUnitTesting(std::string_view project_id = "project-id");
FIRApp *AppForUnitTesting(std::string_view project_id = "project-id");
FIRApp *AppForUnitTesting(FIROptions *options);

}  // namespace testutil
}  // namespace firestore
}  // namespace firebase
#endif

#endif
