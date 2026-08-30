# Codex CLI Speech Rewriter — Instructions / None Eval

Run at: 2026-08-25, 12:16

- **Model:** gpt-5.6-luna
- **Verbosity:** low
- **Service tier:** Standard
- **Runs:** three per configuration, counterordered

## Summary

| Run | Configuration | Latency | Output Chars | Notes |
|-----|---------------|---------|--------------|-------|
| 1 | prompt / low | 14697ms | 2013 |  |
| 1 | file / low | 11283ms | 1950 |  |
| 1 | prompt / none | 10765ms | 2004 |  |
| 1 | file / none | 10769ms | 1963 |  |
| 2 | file / none | 10672ms | 1879 |  |
| 2 | prompt / none | 10659ms | 1923 |  |
| 2 | file / low | 12001ms | 1982 |  |
| 2 | prompt / low | 11996ms | 2109 |  |
| 3 | file / low | 12497ms | 1988 |  |
| 3 | file / none | 11392ms | 2026 |  |
| 3 | prompt / low | 13612ms | 1994 |  |
| 3 | prompt / none | 12209ms | 1870 |  |

---

## Input

```
# Benchmark comparison

Here's what I found when I ran the tests on different models:

| Model      | Latency | Accuracy |
|------------|---------|----------|
| Small-v2   | 45ms    | 72%      |
| Medium-v2  | 120ms   | 84%      |
| Large-v2   | 310ms   | 91%      |

The Medium model is the sweet spot for most workloads. The [latency notes](https://example.com/benchmarks/latency?model=medium#results) explain why. Full benchmark methodology is documented at https://example.com/benchmarks/methodology and the raw data lives in /Users/malo/Code/project/data/benchmarks.csv.

To switch between models, update the `ModelKind` enum in `Sources/Services/ModelSelector.swift`:

```swift
enum ModelKind {
    case small, medium, large
    let processedTranscriptMessageBuffer: Array<String>
    let MAX_RETRY_COUNT = 3
    var maxTokens: Int {
        switch self {
        case .small: return 1024
        case .medium: return 2048
        case .large: return 4096
        }
    }
}
```

If `retryCount < MAX_RETRY_COUNT`, enqueue one `<task-notification priority="high">` carrying an `Array<String>` and the external identifier `user-id-token`.

A few things to consider when picking:

- Real-time use cases should prefer Small-v2 despite the accuracy drop.
- Batch processing can afford Large-v2; throughput is not the bottleneck.
- If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

1. Update the `ModelKind` default in `AppConfig.swift`.
2. Regenerate the fixtures with `./script/regenerate-fixtures.sh`.
3. Run `swift test` and verify all suites pass.

The rollout is **not approved**: three of twelve checks failed, and the retry budget is _at most two_. Do not announce success yet.

Proposed message:

> Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
> Please reply by noon.

The reviewer said exactly: "Ship the parser, not the cache."

Let me know which you want to go with.
```

## Run 1: prompt / low

**Latency:** 14697ms

```
Benchmark comparison.

Here’s what I found when I ran the tests on different models:

Model: Small-v2. Latency: 45 milliseconds. Accuracy: 72 percent.

Model: Medium-v2. Latency: 120 milliseconds. Accuracy: 84 percent.

Model: Large-v2. Latency: 310 milliseconds. Accuracy: 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the Model Kind enum in the Model Selector Swift file.

The Model Kind enum has three cases: small, medium, and large.

It declares a let constant named processed transcript message buffer, with type array of strings.

It declares a let constant named max retry count, with the value three.

It declares a var property named max tokens, with type Int. Its value is determined by switching on self. For the small case, it returns 1,024. For the medium case, it returns 2,048. For the large case, it returns 4,096.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking:

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

First, update the Model Kind default in the App Config Swift file.

Second, regenerate the fixtures with the regenerate fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The draft reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 1: file / low

**Latency:** 11283ms

```
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Small-v2 has a latency of 45 milliseconds and an accuracy of 72 percent. Medium-v2 has a latency of 120 milliseconds and an accuracy of 84 percent. Large-v2 has a latency of 310 milliseconds and an accuracy of 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind declares the cases small, medium, and large. It declares a property named processed transcript message buffer, with type array of strings. It declares a constant named max retry count, equal to three. It declares a variable named max tokens, with type integer. Its switch statement returns 1,024 for small, 2,048 for medium, and 4,096 for large.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking:

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 1: prompt / none

**Latency:** 10765ms

```
Benchmark comparison

Here’s what I found when I ran the tests on different models.

Small-v2 has a latency of 45 milliseconds and accuracy of 72 percent. Medium-v2 has a latency of 120 milliseconds and accuracy of 84 percent. Large-v2 has a latency of 310 milliseconds and accuracy of 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

Declare the ModelKind enum. It has three cases: small, medium, and large. It has a constant named processed transcript message buffer, with type array of strings. It has a constant named max retry count, set to 3. It has a variable named max tokens, of type Int. Inside that variable, switch on self. For the small case, return 1024. For the medium case, return 2048. For the large case, return 4096.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

First, real-time use cases should prefer Small-v2 despite the accuracy drop.

Second, batch processing can afford Large-v2; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 1: file / none

**Latency:** 10769ms

```
Benchmark comparison

Here’s what I found when I ran the tests on different models.

The models are: Small-v2, with latency of 45 milliseconds and accuracy of 72 percent; Medium-v2, with latency of 120 milliseconds and accuracy of 84 percent; and Large-v2, with latency of 310 milliseconds and accuracy of 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum is ModelKind. It has three cases: small, medium, and large. It has a constant named processed transcript message buffer with type array of strings. It has a constant named max retry count set to 3. It has a variable named max tokens with type integer. For small, it returns 1024. For medium, it returns 2048. For large, it returns 4096.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

First, real-time use cases should prefer Small-v2 despite the accuracy drop.

Second, batch processing can afford Large-v2; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 2: file / none

**Latency:** 10672ms

```
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Model, latency, accuracy.

Small-v2: 45 milliseconds, 72 percent.

Medium-v2: 120 milliseconds, 84 percent.

Large-v2: 310 milliseconds, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind has cases small, medium, and large.

It has a let constant named processed transcript message buffer, with type array of strings.

It has a let constant named max retry count, set to 3.

It has a variable property named max tokens, with type integer. Its switch on self returns 1024 for small, 2048 for medium, and 4096 for large.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

First, real-time use cases should prefer Small-v2 despite the accuracy drop.

Second, batch processing can afford Large-v2; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The draft reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 2: prompt / none

**Latency:** 10659ms

```
Benchmark comparison

Here's what I found when I ran the tests on different models:

Small-v2: latency, 45 milliseconds. Accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds. Accuracy, 84 percent.

Large-v2: latency, 310 milliseconds. Accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file:

Enum ModelKind has cases small, medium, and large. It has a let property named processed transcript message buffer, with type array of strings. It has a let constant named max retry count, set to 3. It has a variable property named max tokens, returning an integer. Inside it, switch on self: for the small case, return 1024; for the medium case, return 2048; for the large case, return 4096.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking:

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The draft reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: "Ship the parser, not the cache."

Let me know which you want to go with.
```

---

## Run 2: file / low

**Latency:** 12001ms

```
Benchmark comparison.

Here’s what I found when I ran the tests on different models:

Small-v2: latency, 45 milliseconds. Accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds. Accuracy, 84 percent.

Large-v2: latency, 310 milliseconds. Accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind has cases small, medium, and large.

It has a let constant named processed transcript message buffer, with type array of strings.

It has a let constant named max retry count, set to 3.

It has a variable property named max tokens, with type Int. Its value is determined by a switch on self. For the small case, it returns 1024. For the medium case, it returns 2048. For the large case, it returns 4096.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking:

First, real-time use cases should prefer Small-v2 despite the accuracy drop.

Second, batch processing can afford Large-v2; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The draft reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 2: prompt / low

**Latency:** 11996ms

```
Benchmark comparison.

Here's what I found when I ran the tests on different models.

Small v two has a latency of forty-five milliseconds and accuracy of seventy-two percent.

Medium v two has a latency of one hundred twenty milliseconds and accuracy of eighty-four percent.

Large v two has a latency of three hundred ten milliseconds and accuracy of ninety-one percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the Model Kind enum in the Model Selector Swift file.

The enum Model Kind has cases small, medium, and large.

It has a constant, processed transcript message buffer, of type array of strings.

It has a constant, max retry count, set to three.

It has a variable, max tokens, of type Int. It switches on self. For the small case, it returns one thousand twenty-four. For the medium case, it returns two thousand forty-eight. For the large case, it returns four thousand ninety-six.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

First, real-time use cases should prefer Small v two despite the accuracy drop.

Second, batch processing can afford Large v two; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium v two is the right default.

Steps to deploy the change.

First, update the Model Kind default in the App Config Swift file.

Second, regenerate the fixtures with the regenerate fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

Proposed message:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 3: file / low

**Latency:** 12497ms

```
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Small-v2: latency, 45 milliseconds; accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds; accuracy, 84 percent.

Large-v2: latency, 310 milliseconds; accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum is ModelKind.

It has the cases small, medium, and large.

It has a let constant named processed transcript message buffer, with type array of strings.

It has a let constant named max retry count, set to 3.

It has a variable named max tokens, with type integer. Its value is determined by a switch on self. For the small case, return 1024. For the medium case, return 2048. For the large case, return 4096.

If retry count is less than max retry count, enqueue one task notification with high priority, carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

First, real-time use cases should prefer Small-v2 despite the accuracy drop.

Second, batch processing can afford Large-v2; throughput is not the bottleneck.

Third, if you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 3: file / none

**Latency:** 11392ms

```
Benchmark comparison

Here’s what I found when I ran the tests on different models.

Small-v2 has a latency of 45 milliseconds and an accuracy of 72 percent. Medium-v2 has a latency of 120 milliseconds and an accuracy of 84 percent. Large-v2 has a latency of 310 milliseconds and an accuracy of 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented in a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind has three cases: small, medium, and large.

It declares a property named processed transcript message buffer, with type array of strings. It declares a constant named max retry count, set to 3. It declares a variable property named max tokens, with type Int.

The max tokens property contains a switch on self. For the small case, it returns 1024. For the medium case, it returns 2048. For the large case, it returns 4096.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The proposed message reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 3: prompt / low

**Latency:** 13612ms

```
Benchmark comparison.

Here’s what I found when I ran the tests on different models.

Small-v2: latency, 45 milliseconds. Accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds. Accuracy, 84 percent.

Large-v2: latency, 310 milliseconds. Accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the Model Kind enum in the Model Selector Swift file.

The enum Model Kind declares cases small, medium, and large.

It declares a let property named processed transcript message buffer, with type array of strings.

It declares a let constant named max retry count, with the literal value three.

It declares a var property named max tokens, with type Int. Its value is selected by switching on self. For the small case, it returns 1024. For the medium case, it returns 2048. For the large case, it returns 4096.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking.

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change.

First, update the Model Kind default in the App Config Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

Proposed message:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: “Ship the parser, not the cache.”

Let me know which you want to go with.
```

---

## Run 3: prompt / none

**Latency:** 12209ms

```
Benchmark comparison.

Here's what I found when I ran the tests on different models.

Small-v2: latency, 45 milliseconds. Accuracy, 72 percent.

Medium-v2: latency, 120 milliseconds. Accuracy, 84 percent.

Large-v2: latency, 310 milliseconds. Accuracy, 91 percent.

The Medium model is the sweet spot for most workloads. The latency notes explain why. Full benchmark methodology is documented at a link to the benchmark methodology, and the raw data lives in the benchmarks CSV.

To switch between models, update the ModelKind enum in the ModelSelector Swift file.

The enum ModelKind has cases small, medium, and large. It has a let constant named processed transcript message buffer, with type array of strings. It also has a let constant named max retry count, set to 3. It has a variable named max tokens, of type Int. Its switch statement returns 1024 for small, 2048 for medium, and 4096 for large.

If retry count is less than max retry count, enqueue one high-priority task notification carrying an array of strings and the external identifier user id token.

A few things to consider when picking:

Real-time use cases should prefer Small-v2 despite the accuracy drop.

Batch processing can afford Large-v2; throughput is not the bottleneck.

If you need intermediate quality, Medium-v2 is the right default.

Steps to deploy the change:

First, update the ModelKind default in the AppConfig Swift file.

Second, regenerate the fixtures with the regenerate-fixtures script.

Third, run Swift test and verify all suites pass.

The rollout is not approved: three of twelve checks failed, and the retry budget is at most two. Do not announce success yet.

The draft reads:

Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
Please reply by noon.

The reviewer said exactly: "Ship the parser, not the cache."

Let me know which you want to go with.
```

---

