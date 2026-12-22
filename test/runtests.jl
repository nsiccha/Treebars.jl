using SelectiveTests

run_test_items(; root=dirname(@__DIR__), item_flag="--htmxo-test", verbose=true)
