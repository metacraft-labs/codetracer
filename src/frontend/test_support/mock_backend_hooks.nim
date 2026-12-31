## Test support over `viewmodel/backend/mock_backend`.

import ../viewmodel/backend/mock_backend

proc failDeferred*(mock: MockBackendService; message: string) =
  ## Fail the oldest outstanding deferred `send` with `message`.
  mock.failDeferredAt(0, message)
