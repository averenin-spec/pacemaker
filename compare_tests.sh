#!/bin/bash
# Compare failed test outputs

TESTS=(
    "params-2"
    "migrate-shutdown"
    "bug-1820-1"
    "promoted-9"
    "594"
    "662"
    "797"
    "dc-fence-ordering"
)

mkdir -p cts/scheduler/to_delete

for test in "${TESTS[@]}"; do
    echo "Processing $test..."

    # Generate new summary
    ./tools/crm_simulate -x cts/scheduler/xml/${test}.xml -S 2>&1 \
        > cts/scheduler/to_delete/${test}.new

    # Open diff in VSCode
    code --diff \
        cts/scheduler/summary/${test}.summary \
        cts/scheduler/to_delete/${test}.new

    # Small delay to let VSCode open
    sleep 0.5
done

echo "All comparisons opened in VSCode"
