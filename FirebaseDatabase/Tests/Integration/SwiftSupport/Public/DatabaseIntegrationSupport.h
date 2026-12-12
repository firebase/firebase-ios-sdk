/*
 * Copyright 2026 Google LLC
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

// Umbrella header for the DatabaseIntegrationSupport module. Import every header in this directory
// here: Clang doesn't notice headers added to an umbrella directory, so a module map that lists the
// directory can keep using a stale precompiled module.

#import "FIRDatabaseTestSupport+Auth.h"
#import "FIRDatabaseTestSupport+Listens.h"
#import "FIRDatabaseTestSupport+Realtime.h"
#import "FIRDatabaseTestSupport+Transactions.h"
#import "FIRDatabaseTestSupport.h"
