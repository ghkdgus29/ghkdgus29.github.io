---
layout: post
author: Hyun 
title: Fine-Tuning a RAG Document Filter with LoRA
date:   2026-12-06 20:52:00 +0900
excerpt: "Raising the F1 of a RAG chatbot's LLM filter, which kept missing the right documents, by fine-tuning it with LoRA. From dataset preparation to a custom training loop and fixing slow training"
categories:
 - Research
 - LoRA
 - RAG
lang: en
lang_ref: /Fine-Tuning-a-RAG-Document-Filter-with-LoRA-KR/
---

# Introduction
I worked on improving the answer quality of a RAG chatbot that answers from an ERP manual. Looking at the pipeline stage by stage, I found that the LLM filter, which picks the documents to use for the answer out of the retrieved ones, was dropping many of the correct documents. I first tried to raise its accuracy with prompt tuning, but that hit a ceiling, so I decided to fine-tune the filter.

This post covers how I fine-tuned the filter model, Qwen3.6-35B-A3B, with LoRA and raised the filter's document-id F1.

<br>

# The Problem with the LLM Filter
The retrieval pipeline of the RAG chatbot, which uses the ERP manual as the basis for its answers, looks like this.

![Retrieval pipeline of the RAG chatbot](/assets/images/posts/261130-7.png)

To find out which stage loses the correct documents, I measured at each stage the share of correct documents that are still present (recall).

| Stage | Documents left | recall | precision |
|---|---|---|---|
| Union of dense top 20 | 34.0 | 0.951 | 0.039 |
| Top 10 after the reranker | 10.0 | 0.941 | 0.112 |
| LLM filter (before prompt tuning) | 1.89 | 0.895 | 0.680 |
| LLM filter (prompt tuned with GEPA) | 1.33 | 0.873 | 0.840 |
{: .table-auto}

From dense retrieval through the reranker's top 10, recall stays above 0.9. Most of the loss happens at the LLM filter stage.

<br>

When the filter is wrong, the answer is wrong too. Measuring the factual correctness (FC) of the answers by filter outcome shows that the more accurate the filter is, the more accurate the answer is.

| Filter outcome | Answer FC |
|---|---|
| Picked other documents, without the correct one | 0.322 |
| Picked the correct one plus other documents | 0.601 |
| Picked exactly the correct ones (oracle) | 0.897 |
{: .table-auto}


<br>

The first thing I tried to fix the filter was prompt tuning. Optimizing the filter prompt with DSPy's GEPA raised precision from 0.680 to 0.840, but recall actually dropped slightly, from 0.895 to 0.873. Changing the prompt alone did not solve the problem of missing correct documents.

So I decided to fine-tune the filter model itself, for two reasons.

First, unlike an open question such as answer generation, the LLM filter is a closed question: the correct documents are fixed, so it can be graded exactly. That made me expect both building a dataset and fine-tuning to be easy.

Second, there was no good way left to teach it more through the prompt. The filter goes wrong on subtle distinctions between similar documents, and those distinctions have to be shown with examples rather than written down as rules. But one example, which contains 10 whole candidate documents, is over 8,000 tokens, so only a few examples fit in a prompt. Fine-tuning, on the other hand, can put thousands of examples into the weights.

<br>

# Preparing the Dataset
Training the filter requires a question, 10 candidate documents, and a correct/incorrect label for each document. I generated the training data with an LLM.

<br>

## Generating questions
I give the LLM one manual document and have it write "a user question that this document can answer". That document then becomes the correct document for the question.

Out of 1,670 manual documents, I used 1,449, excluding the 221 that are correct documents in the test set. For single-hop questions I generated 2 questions from each of the 1,449 documents. For multi-hop questions I generated 1 question from each of 1,200 document pairs, where a pair links two documents whose embedding cosine similarity is between 0.55 and 0.85. Even when two documents were similar, the LLM was told not to write a question if it judged that no question could link them meaningfully. Each question was randomly assigned one of 3 personas × 4 styles × 3 lengths, and this produced 3,883 questions (2,898 single / 985 multi).

I paid attention to three things while generating the questions.

- Preventing evaluation leakage: the correct documents of the test set were not used as source documents for the training data.
- Multi-hop questions: training on single-hop questions only would probably bias the model toward picking a single answer, so I also generated questions that can only be answered by combining two documents.
- How users write: I also generated questions with typos and colloquial wording, and questions that only list keywords, and included them in the data.

<br>

## Building document candidates
For each generated question, I ran retrieval with exactly the same structure as the production agent and took 10 candidate documents. Putting in 9 randomly chosen documents as wrong answers would make the task too easy. Running the real retrieval brings documents similar to the correct one into the candidates, so the candidate set forces the model to tell apart the similar-but-different documents it actually meets in production.

<br>

## Training data format
One example is made of the three messages that go into the chat template (system, user, assistant). The real prompt and documents are in Korean. They are translated here.

```
[system]
You are a reviewer of search results for an ERP manual chatbot. You are given a user question and retrieved document candidates, each with a number.
For each document, decide whether it is needed to answer the question, and write Y if it is and N if it is not.
- Only documents whose body directly contains the answer to the menu, screen, or procedure the question asks about are Y. Documents that merely share the topic are N.
- If the question asks about several things, mark every document that answers any of them as Y.
Output only "[number] Y" or "[number] N", one per line, in document-number order.

[user]
Question: (user question)

Document candidates:
[1] (title and body)
[2] (title and body)
...
[10] (title and body)

[assistant]
[1] N
[2] Y
[3] N
...
[10] N
```

The output is one Y/N line per document, instead of a list of the correct document numbers, so that the model's confidence in each per-document decision can be read as a score. Each line has exactly one Y/N slot, so the probability that the model generates Y in that slot can be used as the score of that document. With a format that lists numbers, per-document probabilities are hard to get cleanly.

<br>

## Characteristics of the resulting dataset
- Only questions whose correct documents are all among the 10 candidates were used as training data.

| split | Questions (single / multi) | Y / N labels | Tokens, median / max | Total |
|---|---|---|---|---|
| train | 2,950 (2,447 / 503) | 3,453 / 26,047 | 8,308 / 13,649 | 24.7M |
| val | 303 (268 / 35) | 338 / 2,692 | 8,478 / 13,302 | 2.6M |
| test | 300 (240 / 60) | 343 / 2,657 | 8,432 / 12,770 | 2.5M |
{: .table-auto}

- One example is 8,000 to 14,000 tokens, because it contains the full body of 10 documents.

- 88% of the labels are N.
Answering N for everything already gets 88% right, so there is a risk that the model leans toward "N unless clearly otherwise". In case performance suffered, I added an option that counts the loss of Y tokens several times over (`--y-weight`).

However, in production too, only 1 or 2 of the 10 candidates are correct, so this ratio is the real distribution. I therefore decided to train without the weight first and judge from the evaluation whether the weight was needed. To give the conclusion first, performance was good without it.

<br>

# Implementing the Training Loop
The full code of the training script `train_lora.py` is below. The following sections walk through this script part by part, together with the background needed to understand it.

```python
import argparse
import json
import random
import sys
import time
from pathlib import Path

import torch
import torch.nn.functional as F

import config  


def pick_device() -> str:
    return "cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu"


def load_jsonl(path: Path) -> list[dict]:
    with path.open(encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def encode(tok, messages: list[dict]) -> tuple[list[int], int]:
    kw = dict(tokenize=True, enable_thinking=False, return_dict=False)
    full = tok.apply_chat_template(messages, **kw)
    prompt = tok.apply_chat_template(messages[:2], add_generation_prompt=True, **kw)
    assert full[: len(prompt)] == prompt, "the generation prompt differs from the start of the full sequence"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)


def answer_loss(model, ids: torch.Tensor, p_len: int, y_id: int, y_weight: float, n_pad: int = 0) -> torch.Tensor:
    """Cross-entropy on the answer tokens only (positions P..L-1). Token t is predicted by the logits at position t-1, so only the logits at positions P-1..L-2 are computed.
    If n_pad pad tokens follow ids (length L+n_pad), that many more positions are computed and only the first A are used - the model is causal, so trailing pads do not affect earlier positions."""
    n_answer = ids.shape[1] - n_pad - p_len
    out = model(input_ids=ids, logits_to_keep=n_answer + 1 + n_pad, use_cache=False)
    logits = out.logits[0, :n_answer].float()  # positions P-1 .. L-2
    targets = ids[0, p_len : p_len + n_answer]  # tokens P .. L-1
    ce = F.cross_entropy(logits, targets, reduction="none")
    weight = torch.where(targets == y_id, torch.tensor(y_weight, device=ce.device), torch.tensor(1.0, device=ce.device))
    return (ce * weight).sum() / weight.sum()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=config.BASE_MODEL)
    ap.add_argument("--data", type=Path, default=config.SFT_DIR, help="folder containing train.jsonl")
    ap.add_argument("--out", type=Path, required=True, help="folder to save the adapter in")
    ap.add_argument("--lora-experts", action="store_true", help="also apply LoRA to the 3-D expert parameters (PEFT target_parameters)")
    ap.add_argument("--y-weight", type=float, default=1.0, help="loss weight for the ' Y' token (1 = none)")
    ap.add_argument("--lr", type=float, default=config.LEARNING_RATE)
    ap.add_argument("--accum", type=int, default=config.GRAD_ACCUM)
    ap.add_argument("--max-steps", type=int, help="limit on the number of optimizer steps (smoke test)")
    ap.add_argument("--limit", type=int, help="use only the first N examples")
    ap.add_argument("--save-every", type=int, default=50, help="save the adapter every N optimizer steps")
    ap.add_argument("--seed", type=int, default=config.SEED)
    args = ap.parse_args()

    from peft import LoraConfig, get_peft_model
    from transformers import AutoModelForCausalLM, AutoTokenizer

    device = pick_device()
    tok = AutoTokenizer.from_pretrained(args.model)
    y_id = tok.encode(" Y", add_special_tokens=False)
    assert len(y_id) == 1, f"' Y' is not a single token: {y_id}"
    y_id = y_id[0]
    assert tok.pad_token_id is not None, "no pad token (needed for PAD_MULTIPLE padding)"

    rows = load_jsonl(args.data / "train.jsonl")[: args.limit]
    examples = [encode(tok, r["messages"]) for r in rows]
    lengths = [len(ids) for ids, _ in examples]
    print(f"{len(examples)} examples | median tokens {sorted(lengths)[len(lengths) // 2]} max {max(lengths)} | device {device}")

    model = AutoModelForCausalLM.from_pretrained(args.model, dtype=torch.bfloat16, device_map=device, experts_implementation=config.EXPERTS_IMPLEMENTATION)
    model.config.use_cache = False
    model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
    model.enable_input_require_grads()
    lora = LoraConfig(r=config.LORA_R, lora_alpha=config.LORA_ALPHA, lora_dropout=0.0, task_type="CAUSAL_LM",
                      target_modules=config.LORA_TARGET_MODULES, target_parameters=config.LORA_TARGET_PARAMETERS if args.lora_experts else None)
    model = get_peft_model(model, lora)
    model.print_trainable_parameters()

    params = [p for p in model.parameters() if p.requires_grad]
    total_steps = min(len(examples) // args.accum, args.max_steps or 10**9)
    warmup = max(1, int(total_steps * config.WARMUP_RATIO))
    opt = torch.optim.AdamW(params, lr=args.lr, weight_decay=0.0)
    sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: s / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))
    print(f"{total_steps} optimizer steps (warmup {warmup}), accum {args.accum}, lr {args.lr}, y_weight {args.y_weight}, lora_experts {args.lora_experts}")

    order = list(range(len(examples)))
    random.Random(args.seed).shuffle(order)
    model.train()
    args.out.mkdir(parents=True, exist_ok=True)
    log = (args.out / "train_log.jsonl").open("a", encoding="utf-8")
    t0, tokens, losses, opt_step = time.time(), 0, [], 0
    for i, idx in enumerate(order[: total_steps * args.accum]):
        ids, p_len = examples[idx]
        n_pad = (-len(ids)) % config.PAD_MULTIPLE  # pad the length to a multiple of PAD_MULTIPLE (see config: reduces the cost of recompiling the kernel for every new length)
        tokens += len(ids)
        ids = torch.tensor(ids + [tok.pad_token_id] * n_pad, device=device)[None]
        loss = answer_loss(model, ids, p_len, y_id, args.y_weight, n_pad)
        (loss / args.accum).backward()
        losses.append(loss.item())
        if (i + 1) % args.accum == 0:
            torch.nn.utils.clip_grad_norm_(params, 1.0)
            opt.step()
            sched.step()
            opt.zero_grad(set_to_none=True)
            opt_step += 1
            elapsed = time.time() - t0
            rec = {"step": opt_step, "loss": sum(losses[-args.accum:]) / args.accum, "lr": sched.get_last_lr()[0], "tokens_per_s": tokens / elapsed,
                   "elapsed_min": elapsed / 60, "max_mem_gb": torch.cuda.max_memory_allocated() / 1e9 if device == "cuda" else None}
            print(json.dumps(rec, ensure_ascii=False), flush=True)
            log.write(json.dumps(rec) + "\n")
            log.flush()
            if opt_step % args.save_every == 0:
                model.save_pretrained(args.out)
    model.save_pretrained(args.out)
    print(f"saved: {args.out} | {tokens} tokens in total, {(time.time() - t0) / 60:.1f} min")


if __name__ == "__main__":
    main()
```

<br>

## An LLM is a next-token classifier
Given the input tokens, an LLM picks "the token that comes next" from its whole vocabulary. The vocabulary of Qwen3.6 has 248,320 tokens, so it is solving a classification problem with 248,320 classes. The structure of an LLM can be drawn simply as follows.

![Structure of an LLM as tensor shapes, from input_ids to probs](/assets/images/posts/261130-8.png)

The point to remember here is that the logits at position `n-1` predict token `n`.

Also, training does not generate tokens one at a time. The whole correct sentence is fed in, forward runs once, and at every position at the same time we measure how well the logits there predicted the next (correct) token. This is called teacher forcing.

Training the filter (SFT, supervised fine-tuning) adds one condition. The front part of the input (the instruction, the question, the 10 documents) is a prompt that the model only reads, and only the back part (`[1] N\n[2] Y ...`) is the answer the model has to learn. So the loss is computed only at the positions that predict answer tokens, and the prompt part is left out. In the real data the prompt is about 8,300 tokens and the answer about 52, so if the loss included the prompt, 99% of the training would be "guess the next character of the manual text".

In summary, the training code has to do the following.

1. Turn the messages into tokens and find the boundary where the answer starts → `encode()`
2. Compute the loss only at the answer token positions → `answer_loss()`
3. Update the parameters in the direction that reduces that loss. Only the LoRA parameters are updated, not all 35B → `main()`

<br>

## `encode()`
`encode()` turns the messages into tokens and finds the boundary between the prompt and the answer.

```python
def encode(tok, messages: list[dict]) -> tuple[list[int], int]:
    kw = dict(tokenize=True, enable_thinking=False, return_dict=False)
    full = tok.apply_chat_template(messages, **kw)
    prompt = tok.apply_chat_template(messages[:2], add_generation_prompt=True, **kw)
    assert full[: len(prompt)] == prompt, "the generation prompt differs from the start of the full sequence"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)
```

<br>

### chat template

```python
    full = tok.apply_chat_template(messages, **kw)
```

An LLM only takes one continuous piece of text as input, so a list of messages split into system, user, and assistant cannot be fed in as is. The chat template stored in the tokenizer converts the message list into one long text. The Qwen template wraps each message as `<|im_start|>role\ncontent<|im_end|>\n` and concatenates them in order.

```
<|im_start|>system
You are a reviewer of search results for an ERP manual chatbot. ...<|im_end|>
<|im_start|>user
Question: ...

Document candidates:
[1] ...<|im_end|>
<|im_start|>assistant
<think>

</think>

[1] N
[2] Y
...
[10] N<|im_end|>
```

`<|im_start|>` and `<|im_end|>` are special tokens, one token each. Of these, `<|im_end|>` is also the end-of-generation (eos) token, so generation stops when the model emits it.

`enable_thinking=False` turns off the thinking (reasoning) feature of Qwen3. It is the same as putting an empty `<think>\n\n</think>\n\n` block before the assistant turn. The production filter runs with thinking turned off, so the training data is built in the same shape.

`return_dict=False` means the token id list is returned as is. Without it, a dict-like object is returned by default.

<br>

### Finding the answer tokens

```python
    full = tok.apply_chat_template(messages, **kw)
    prompt = tok.apply_chat_template(messages[:2], add_generation_prompt=True, **kw)
    assert full[: len(prompt)] == prompt, "the generation prompt differs from the start of the full sequence"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)
```

To apply the loss to the answer only, we need to know where in the token sequence the answer starts. For this, two token sequences are built. `full` contains everything: system, user, and assistant (the answer). `prompt` contains only system and user, with `add_generation_prompt=True`.

With `add_generation_prompt=True`, the header of the assistant turn, `<|im_start|>assistant\n<think>\n\n</think>\n\n`, is appended at the end. The text ends right where the assistant's answer begins, so the model continues from there and generates the answer. This `prompt` is exactly the input that production sends when it calls the model.

![Comparison of the prompt and full token sequences. Their front parts are identical, so P = len(prompt) is where the answer starts](/assets/images/posts/261130-9.png)


However, it is not always guaranteed that the front part of `full` equals `prompt`. It holds only when the template author wrote "the header placed before an assistant message" and "the header appended when `add_generation_prompt=True`" to be identical character for character. So an assert checks that the two are exactly the same.

Finally, the model stops at `<|im_end|>`, so nothing after it needs to be learned. The position `end` of the last `<|im_end|>` is found and only `full[: end + 1]` is used.

<br>

## `answer_loss()`: cross-entropy on the answer tokens only

```python
def answer_loss(model, ids: torch.Tensor, p_len: int, y_id: int, y_weight: float, n_pad: int = 0) -> torch.Tensor:
    n_answer = ids.shape[1] - n_pad - p_len
    out = model(input_ids=ids, logits_to_keep=n_answer + 1 + n_pad, use_cache=False)
    logits = out.logits[0, :n_answer].float()  # positions P-1 .. L-2
    targets = ids[0, p_len : p_len + n_answer]  # tokens P .. L-1
    ce = F.cross_entropy(logits, targets, reduction="none")
    weight = torch.where(targets == y_id, torch.tensor(y_weight, device=ce.device), torch.tensor(1.0, device=ce.device))
    return (ce * weight).sum() / weight.sum()
```

<br>

### cross-entropy = -log P(correct answer)

```python
    ce = F.cross_entropy(logits, targets, reduction="none")
```

The loss of a classification problem measures "how close to 1 is the probability given to the correct class". It is computed in three steps.

1. The model produces a score (logits) for each class.
2. softmax turns the scores into probabilities that sum to 1: `exp(score) / sum of exp(score)`
3. Take `-log` of the probability of the correct class.

Let's compute it by hand with 3 classes. If the logits are `[3, 1.5, 0]`, we get the following.

```
exp        = [20.09, 4.48, 1.00]     sum 25.57
softmax    = [0.7856, 0.1753, 0.0391]

if the answer is class 0   loss = -log 0.7856 = 0.24
if the answer is class 2   loss = -log 0.0391 = 3.24
```

If a high probability was given to the correct class the loss is small, and if a low probability was given the loss is large.

`F.cross_entropy(logits, targets)` computes the three steps above in one call. With `reduction="none"`, it does not average over all tokens and returns the per-token values as a vector.

<br>

### Pairs shifted by one position

```python
    logits = out.logits[0, :n_answer].float()  # positions P-1 .. L-2
    targets = ids[0, p_len : p_len + n_answer]  # tokens P .. L-1
```
> logits are the model's predictions, targets are the correct answers

Let the total length be L, the prompt length P, and the number of answer tokens A (L = P + A). The answer tokens are tokens `P .. L-1`. Token `t` is predicted by the logits at position `t-1`, so the logits we need are those at positions `P-1 .. L-2`. Predictions and correct answers pair up shifted by one position.

![The logits at positions P-1 through L-2 predict tokens P through L-1](/assets/images/posts/261130-10.png)

<br>

### Saving GPU memory

```python
    out = model(input_ids=ids, logits_to_keep=n_answer + 1 + n_pad, use_cache=False)
```

The size of the logits is `[1, L, vocabulary]`. The longest example is 13,649 tokens, which works out as follows.

```
13,649 tokens × 248,320 vocabulary × 4 bytes (fp32) ≈ 13.5GB
```

That means a 13.5GB tensor is created every time one example is forwarded. This tensor is copied a few more times during the loss computation and backward, so a 96GB GPU whose weights alone take 72GB cannot handle it.

But the loss actually needs only about 52 answer positions. `logits_to_keep=n` makes the model compute lm_head only at the last n positions. The model still processes the full length, but the final step that turns hidden vectors into vocabulary scores runs only at the last n positions. Passing `n_answer + 1` gives the logits at positions `P-1 .. L-1`, of which the first `n_answer` (positions `P-1 .. L-2`) are used. The number of positions computed drops to about 53, so the logits take about 53MB.

`use_cache=False` keeps the model from building the KV cache used for generation. The KV cache is a device for speeding up inference, so training does not need it.

<br>

### Y weight

```python
weight = torch.where(targets == y_id, y_weight, 1.0)
return (ce * weight).sum() / weight.sum()
```

`torch.where(condition, a, b)` puts a where the condition is true and b where it is false. Here it puts `y_weight` only where the correct token is `" Y"`, and 1 everywhere else.

For example, if the losses of 4 tokens (Y, N, N, Y) are `[0.5, 0.1, 0.2, 0.4]` and `y_weight = 3`, we get the following.

```
ce     = [0.5, 0.1, 0.2, 0.4]
weight = [ 3 ,  1 ,  1 ,  3 ]
loss   = (0.5×3 + 0.1×1 + 0.2×1 + 0.4×3) / (3+1+1+3) = 3.0 / 8 = 0.375
```

A plain average would be 0.3, and with a weight of 3 on Y it becomes 0.375. Missing a Y now produces a larger loss. For the main training run I planned to start with 1 and raise the Y weight if the numbers did not improve, but the numbers were good, so in the end I never used a different weight.


<br>

## Loading the tokenizer and the data

```python
device = pick_device()
tok = AutoTokenizer.from_pretrained(args.model)
y_id = tok.encode(" Y", add_special_tokens=False)
assert len(y_id) == 1, f"' Y' is not a single token: {y_id}"
y_id = y_id[0]
assert tok.pad_token_id is not None, "no pad token (needed for PAD_MULTIPLE padding)"

rows = load_jsonl(args.data / "train.jsonl")[: args.limit]
examples = [encode(tok, r["messages"]) for r in rows]
```

Splitting `[1] Y` into tokens gives `[`, `1`, `]`, `" Y"`. `" Y"` with a leading space and `"Y"` without one are separate tokens with different ids in the vocabulary, so the id of `" Y"`, the one that actually appears in the answer, is looked up in advance. Passing `add_special_tokens=False` when encoding keeps the tokenizer from adding special tokens that mark boundaries rather than characters, such as start-of-sentence or end-of-sentence.

All 2,950 examples are tokenized at startup and kept in memory.

<br>

## Loading the model and memory settings

```python
model = AutoModelForCausalLM.from_pretrained(args.model, dtype=torch.bfloat16, device_map=device, experts_implementation=config.EXPERTS_IMPLEMENTATION)
model.config.use_cache = False
model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
model.enable_input_require_grads()
```

`dtype=torch.bfloat16` means each parameter is loaded as 2 bytes (35B × 2 bytes ≈ 72GB). With fp32 (4 bytes), the weights alone would be 140GB and would not fit on a 96GB GPU.

`device_map=device` puts the whole model on a single GPU.

`experts_implementation` is the argument that selects how the MoE experts are computed. The default is `eager`, which computes the experts one after another, but for the main training run I set it to `grouped_mm` (`config.EXPERTS_IMPLEMENTATION = "grouped_mm"`). The reason for the change is explained in [Cause 2](#cause-2-the-moe-expert-computation-was-a-cpu-bottleneck).

<br>

### gradient checkpointing

```python
model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
```

Of the 96GB of GPU memory, the weights take 72GB, so about 24GB is left for training. But during training, besides the weights, the intermediate values computed in forward have to be kept in memory. When the input is long, such as 13k tokens, these intermediate values exceed the remaining 24GB. Gradient checkpointing reduces how much of these intermediate values is stored, so that training fits in the remaining memory.

Training consists of two phases, forward (input → loss) and backward (loss → the gradient of each parameter). Backward walks back through the operations in reverse, and computing the weight gradient of an operation requires the value that came into that operation during forward.

Let's look at an example with single numbers. Suppose a layer contains two multiplications, the input of the layer is $$x = 2$$, the weights are $$w_1 = 3$$ and $$w_2 = 0.5$$, and the correct answer is 1.

Forward

| Step | Computation | Result |
|---|---|---|
| Operation 1 | $$h = w_1 \times x = 3 \times 2$$ | $$h = 6$$ |
| Operation 2 | $$y = w_2 \times h = 0.5 \times 6$$ | $$y = 3$$ |
| loss | $$L = (y - 1)^2 = 2^2$$ | $$L = 4$$ |
{: .table-auto}

Backward

The expressions to differentiate are $$L = (y - 1)^2$$, $$y = w_2 \times h$$, and $$h = w_1 \times x$$. The goal of backward is to get $$\partial L / \partial w_2$$ and $$\partial L / \partial w_1$$, the derivatives with respect to each weight. The expressions are nested, so the chain rule (outer derivative × inner derivative) peels them off one layer at a time, starting from the outside (the loss).

| Chain rule | Computation | Forward value needed |
|---|---|---|
| $$\dfrac{\partial L}{\partial y} = 2(y - 1)$$ | $$2 \times (3 - 1) = 4$$ | $$y = 3$$ |
| $$\dfrac{\partial L}{\partial w_2} = \dfrac{\partial L}{\partial y} \times \dfrac{\partial y}{\partial w_2} = \dfrac{\partial L}{\partial y} \times h$$ | $$4 \times 6 = 24$$ | $$h = 6$$ |
| $$\dfrac{\partial L}{\partial h} = \dfrac{\partial L}{\partial y} \times \dfrac{\partial y}{\partial h} = \dfrac{\partial L}{\partial y} \times w_2$$ | $$4 \times 0.5 = 2$$ | |
| $$\dfrac{\partial L}{\partial w_1} = \dfrac{\partial L}{\partial h} \times \dfrac{\partial h}{\partial w_1} = \dfrac{\partial L}{\partial h} \times x$$ | $$2 \times 2 = 4$$ | $$x = 2$$ |
{: .table-auto}

At the moment the gradient of $$w_2$$ is computed, $$h = 6$$ is needed. So normally, forward keeps the input of every operation (the intermediate values, or activations) in memory, and backward reads them back. In the example, both the layer input $$x$$ and the intermediate value $$h$$ inside the layer have to be stored.

In a real model these intermediate values are not single numbers but tensors of shape `[number of tokens, hidden size]`, and one layer contains several operations. So the amount to store is proportional to `number of layers × operations per layer × number of tokens × hidden size`, and with 13,000 tokens it becomes much larger than the weights.

Gradient checkpointing keeps only the input of each layer and discards the intermediate values inside the layer. When backward reaches that layer, it recomputes the layer's forward from the saved input to restore the intermediate values, and discards them again right after using them. In the example above, only the layer input $$x = 2$$ is kept, the inner value $$h = 6$$ is discarded, and during backward $$h$$ is recomputed from $$x$$ and $$w_1$$. It is a device that trades time for memory.

Checkpointing is turned on by `gradient_checkpointing_enable()`. `use_reentrant` selects which of PyTorch's two checkpointing implementations to use. Both save the same amount of memory. They differ in the condition under which the gradients of the LoRA weights get computed.

| | Old implementation (`use_reentrant=True`) | New implementation (`use_reentrant=False`) |
|---|---|---|
| Memory saving | Yes | Yes |
| What decides whether gradients inside a layer are computed | Only whether the layer input is marked for gradient computation (`requires_grad=True`) | Also whether there is something to train (LoRA weights) inside the layer |
| When the layer input is not marked for gradient computation (`requires_grad=False`) | Gradients inside the layer are not computed. The LoRA weights are not trained | The gradients of the LoRA weights are computed correctly |
| `enable_input_require_grads()` | Required | Not needed |
{: .table-auto}

<br>

## Attaching LoRA

```python
lora = LoraConfig(r=config.LORA_R, lora_alpha=config.LORA_ALPHA, lora_dropout=0.0, task_type="CAUSAL_LM",
                  target_modules=config.LORA_TARGET_MODULES, target_parameters=config.LORA_TARGET_PARAMETERS if args.lora_experts else None)
model = get_peft_model(model, lora)
model.print_trainable_parameters()

params = [p for p in model.parameters() if p.requires_grad]
```

<br>

### Why not train everything
Every parameter being trained needs 3 more values besides the weight itself: 1 gradient, and the 2 states that Adam remembers for each parameter (the average of recent gradients and the average of recent squared gradients). Adam is explained in detail in the [optimizer](#optimizer) section. All three values are tensors of the same size as the weights, so in fp32 they take 4 bytes × 3 = 12 bytes per parameter. 35B × 12 bytes = 420GB. That is impossible on a 96GB GPU that barely holds the weights.

<br>

### How LoRA works
LoRA (Low-Rank Adaptation) freezes $$W$$ in a linear layer $$y = Wx$$ and attaches two small matrices next to it that add a correction.

$$
y = Wx + \frac{\alpha}{r} B(Ax) = \left(W + \frac{\alpha}{r} BA\right) x
$$

If $$W$$ is $$2048 \times 1024$$, then $$A$$ is $$r \times 1024$$ and $$B$$ is $$2048 \times r$$. With $$r = 16$$, the number of parameters in $$A$$ and $$B$$ is 2 to 3% of $$W$$. Only $$A$$ and $$B$$ are trained.

$$B$$ starts at 0. Then before training the correction is exactly 0, so the output is identical to the original model. $$A$$, on the other hand, starts with small random numbers. If both were 0, both gradients would also be 0 and training would never start.

Even though $$W$$ is untouched, the output is the same as that of a model whose weight was changed to $$W + \Delta W$$. Fine-tuning is in the end the job of changing $$W$$ into $$W + \Delta W$$, and LoRA restricts that $$\Delta W$$ to the form $$BA$$. A matrix that can be written as the product of two thin matrices like this is called a low-rank matrix.

<br>

#### What low rank means
Rank is the number of different directions in which a matrix can produce output. In $$BA$$, the width $$r$$ where the two matrices meet is the rank. The smaller $$r$$ is, the fewer directions the output can move in, and the fewer numbers are needed.

Suppose $$r = 1$$ and the input and output each have 3 entries.

![A LoRA example with r = 1. A reduces the 3 inputs to a single number and B spreads that number across the 3 outputs](/assets/images/posts/261130-11.png)

$$A$$ decides what to look at in the input. Here it looks at the first and third entries and ignores the second. $$B$$ decides how to change the output.

| Input $$x$$ | $$Ax$$ | Correction $$B(Ax)$$ |
|---|---|---|
| $$[3, 5, 1]$$ | $$5$$ | $$[5, 10, 15]$$ |
| $$[1, 0, 0]$$ | $$1$$ | $$[1, 2, 3]$$ |
| $$[0, 9, 0]$$ | $$0$$ | $$[0, 0, 0]$$ |
{: .table-auto}

Whatever the input is, the correction is $$[1, 2, 3]$$ multiplied by a single number. The output can move in only one direction, $$[1, 2, 3]$$, so the rank is 1. With $$r = 16$$ the rank is 16.

A pretrained model already has language and knowledge. So adjusting a small number of directions is enough for the change needed to adapt it to a new task.

<br>

### `LoraConfig` values

```python
lora = LoraConfig(r=config.LORA_R, lora_alpha=config.LORA_ALPHA, lora_dropout=0.0, task_type="CAUSAL_LM",
                  target_modules=config.LORA_TARGET_MODULES, target_parameters=config.LORA_TARGET_PARAMETERS if args.lora_experts else None)
```

| Argument | Value | Meaning |
|---|---|---|
| `r` | 16 | Width of the correction path. The number of parameters is proportional to r. A conservative value, chosen because a Y/N decision is not a hard task |
| `lora_alpha` | 32 | The scale multiplied into the correction is `alpha / r` = 2. `alpha = 2r` is the convention |
| `lora_dropout` | 0.0 | A guard against overfitting that randomly zeroes part of the input of the LoRA path during training. Set to 0 because only 1 epoch is run and there is little room to overfit |
| `task_type` | `"CAUSAL_LM"` | Marks the model as a next-token prediction model |
| `target_modules` | 10 names | Names of the linear layers to attach LoRA to |
{: .table-auto}

<br>

### `target_modules`
A model contains hundreds of linear layers (`nn.Linear`) that compute `y = W x`, and each has a name. For example, `model.layers.0.self_attn.q_proj` is the `q_proj` inside the attention of layer 0. If you put the last part of the name in `target_modules`, PEFT finds the linear layers whose names end with it in every layer and attaches LoRA to them.

```python
LORA_TARGET_MODULES = ["q_proj", "k_proj", "v_proj", "o_proj", "in_proj_qkv", "in_proj_z", "out_proj", "gate_proj", "up_proj", "down_proj"]
```

| Name | What it does |
|---|---|
| `q_proj` (query) | Builds the vector that represents "what the current token is looking for" |
| `k_proj` (key) | Builds the vector that represents "what each token has" |
| `v_proj` (value) | Builds the content that a selected token actually hands over |
| `o_proj` (output) | Turns the collected content into a form that can be added to the token vector |
| `in_proj_qkv`, `in_proj_z`, `out_proj` | Linear layers of the linear-attention layers. Only the names differ. Like q, k, v, and o above, they are used to bring in information from other tokens |
| `gate_proj`, `up_proj`, `down_proj` | Linear layers of the MLP. They process the token's vector using the information that attention brought in |
{: .table-auto}

LoRA is not attached to the 256 experts through `target_modules`. There is an option that attaches it to them separately (`target_parameters`), but I did not use it in the main training run because of the risk of running out of memory.

<br>

### `get_peft_model`
`LoraConfig` is only an object that holds settings. What actually changes the model is `get_peft_model`. This function does three things.

1. It freezes every parameter of the model (`requires_grad=False`).
2. It replaces each linear layer whose name matches `target_modules` with a layer that holds the original weight `W` together with the new weights `lora_A` and `lora_B`.
3. It sets only the newly created `lora_A` and `lora_B` to `requires_grad=True`.

After that, `params = [p for p in model.parameters() if p.requires_grad]` picks out only the LoRA parameters. Passing this list to the optimizer means only LoRA is trained.

<br>

## Summary of the memory-saving methods
The memory-saving methods that have come up so far are as follows.

| Method | What it reduces |
|---|---|
| `logits_to_keep` | logits (13.5GB → tens of MB) |
| gradient checkpointing | The activations stored for each layer |
| LoRA | Gradients and Adam state (420GB → the amount for 19M parameters) |
{: .table-auto}

<br>

## optimizer and learning-rate schedule

```python
total_steps = min(len(examples) // args.accum, args.max_steps or 10**9)
warmup = max(1, int(total_steps * config.WARMUP_RATIO))
opt = torch.optim.AdamW(params, lr=args.lr, weight_decay=0.0)
sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: s / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))
```

<br>

### optimizer

```python
opt = torch.optim.AdamW(params, lr=args.lr, weight_decay=0.0)
```

An optimizer is a rule for updating parameters with gradients. The simplest rule, SGD, is `w ← w − lr × gradient`. Here `lr` (the learning rate) is the size of one step.

AdamW remembers, for each parameter, the average of recent gradients (the direction) and the average of their squares (the magnitude), so it moves with a similar step size regardless of how large the gradient is. The update is `w ← w − lr × (average of gradients) / √(average of squared gradients)`. The W at the end of the name stands for weight decay (a device that shrinks the weights a little at every step to prevent overfitting), but here it is turned off with `weight_decay=0.0`, so this is effectively Adam.

<br>

### Number of steps

```python
total_steps = min(len(examples) // args.accum, args.max_steps or 10**9)
```

`args.accum` is 8. It means the LoRA parameters are updated once every 8 examples. So `total_steps = 2950 // 8 = 368`, and 1 epoch is 368 steps. The 6 examples left over after grouping by 8 are not used.

<br>

### warmup and linear decay

```python
sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: s / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))
```

The learning rate is not the same value from start to finish.

- warmup: right after the start, the "average of recent gradients" that Adam remembers is still rough, so a large step is risky. The lr is therefore raised gradually from 0 over the first few steps.
- linear decay: after that, the lr decreases along a straight line and reaches 0 at the end. The closer to the end, the finer the adjustments.

`LambdaLR` builds the schedule from a function that takes the step number `s` and returns "the factor to multiply the base lr by".

<br>

## The training loop

```python
order = list(range(len(examples)))
random.Random(args.seed).shuffle(order)
model.train()
args.out.mkdir(parents=True, exist_ok=True)
log = (args.out / "train_log.jsonl").open("a", encoding="utf-8")
t0, tokens, losses, opt_step = time.time(), 0, [], 0
for i, idx in enumerate(order[: total_steps * args.accum]):
    ids, p_len = examples[idx]
    n_pad = (-len(ids)) % config.PAD_MULTIPLE
    tokens += len(ids)
    ids = torch.tensor(ids + [tok.pad_token_id] * n_pad, device=device)[None]
    loss = answer_loss(model, ids, p_len, y_id, args.y_weight, n_pad)
    (loss / args.accum).backward()
    losses.append(loss.item())
    if (i + 1) % args.accum == 0:
        torch.nn.utils.clip_grad_norm_(params, 1.0)
        opt.step()
        sched.step()
        opt.zero_grad(set_to_none=True)
        opt_step += 1
        # (logging and saving the adapter)
model.save_pretrained(args.out)
```

<br>

### Forwarding one example at a time

```python
for i, idx in enumerate(order[: total_steps * args.accum]):
    ids, p_len = examples[idx]
    n_pad = (-len(ids)) % config.PAD_MULTIPLE
    tokens += len(ids)
    ids = torch.tensor(ids + [tok.pad_token_id] * n_pad, device=device)[None]
```

Three values are used inside the loop.

- `ids`: a list of integers, one example converted to token ids. The prompt, the answer, and the eos are joined in one line.
- `p_len`: the number of tokens in the prompt part. It is used to tell where the answer starts.
- `n_pad`: the number of pad tokens appended at the end to make the length a multiple of 128 (`config.PAD_MULTIPLE = 128`)

`(-len(ids)) % 128` computes how many are missing to reach the next multiple of 128. For a length of 8,308 it gives 12, so 12 pads are appended to make 8,320, and if the length is already a multiple of 128 it gives 0. This is done to speed up training by reducing the number of distinct lengths. The optimized kernel is recompiled for every input length it has not seen before, so making the lengths come out only as multiples of 128 reduces the number of compilations.

The `[None]` in `torch.tensor(...)[None]` adds one dimension at the front, turning `[L]` into `[1, L]`. The model takes the shape `[batch, length]`, and here the batch is always 1.

The reason several examples are not grouped into a batch and forwarded at once is memory. One example is 8k to 14k tokens, so a single one already nearly fills the GPU.

<br>

### gradient accumulation

```python
for i, idx in enumerate(order[: total_steps * args.accum]):
    # ...
    loss = answer_loss(model, ids, p_len, y_id, args.y_weight, n_pad)
    (loss / args.accum).backward()
    losses.append(loss.item())
    if (i + 1) % args.accum == 0:
        # ...
        opt.step()
        sched.step()
        opt.zero_grad(set_to_none=True)
        opt_step += 1
        # (logging and saving the adapter)
```

Averaging the gradients of several examples cancels out what is peculiar to each example and leaves the common direction. Normally this average is obtained by grouping examples into a batch. But batches cannot be used here because of memory, so the examples are fed in one at a time while the gradients are accumulated. PyTorch's `backward()` adds to the gradient instead of overwriting it, so the average gradient of a batch can be obtained even when the examples are fed in one at a time.

![The gradients of 8 examples are accumulated, then opt.step() updates once and opt.zero_grad() clears them](/assets/images/posts/261130-12.png)

The three lines called after processing 8 examples each do the following.

- `opt.step()`: updates the LoRA parameters with the accumulated gradient.
- `sched.step()`: advances the learning-rate schedule by one step.
- `opt.zero_grad(set_to_none=True)`: clears the gradient. Without this, the gradients of the next 8 examples would keep being added on top of the previous ones. `set_to_none=True` removes the gradient entirely instead of filling it with 0, which saves a little memory.

<br>

### gradient clipping

```python
for i, idx in enumerate(order[: total_steps * args.accum]):
    # ... 
    if (i + 1) % args.accum == 0:
        torch.nn.utils.clip_grad_norm_(params, 1.0)
        opt.step()
        sched.step()
        opt.zero_grad(set_to_none=True)
        opt_step += 1
        # (logging and saving the adapter)
```

`clip_grad_norm_(params, 1.0)` treats the gradients of all LoRA parameters as one long vector, and if its length exceeds 1.0, shrinks the length to 1.0 while keeping the direction. This keeps one occasional huge gradient from ruining the training.

<br>

### Logging and saving

```python
elapsed = time.time() - t0
rec = {"step": opt_step, "loss": sum(losses[-args.accum:]) / args.accum, "lr": sched.get_last_lr()[0], "tokens_per_s": tokens / elapsed,
       "elapsed_min": elapsed / 60, "max_mem_gb": torch.cuda.max_memory_allocated() / 1e9 if device == "cuda" else None}
print(json.dumps(rec, ensure_ascii=False), flush=True)
log.write(json.dumps(rec) + "\n")
log.flush()
if opt_step % args.save_every == 0:
    model.save_pretrained(args.out)
```

One log line is written per step.

| Value | Description |
|---|---|
| `loss` | Average over the last 8 examples |
| `lr` | The current learning rate. Used to check that the schedule moves as intended |
| `tokens_per_s` | Processing speed |
| `max_mem_gb` | Peak GPU memory usage |
{: .table-auto}

For a PEFT model, `model.save_pretrained()` saves only the adapter. It creates `adapter_model.safetensors`, which holds the values of `A` and `B`, and `adapter_config.json`, which holds the settings. The original 72GB of weights is not saved.

<br>

## Summary
So far we have gone through the training script `train_lora.py` from start to finish. To recap, the script does the following, in order.

1. **`encode()`**: puts an example through the chat template to turn it into token ids, and finds the position where the answer starts.
2. **`answer_loss()`**: computes cross-entropy only at the answer positions.
3. **Preparing the model**: loads the weights, turns on gradient checkpointing, and attaches LoRA. The original weights are frozen and only `A` and `B` are trained.
4. **The training loop**: forwards the examples one at a time and accumulates the gradients in groups of 8, limits their size to 1.0, and then updates the LoRA parameters. The learning rate decreases linearly after warmup.
5. **Logging and saving**: writes a log line at every step and saves the adapter at a fixed interval.

In one sentence, it is a loop that "turns examples into tokens, computes cross-entropy at the answer positions, and updates the LoRA parameters every 8 examples". The next chapter covers the problems I ran into while running this script on a real GPU.

<br>

# Training and Troubleshooting

## RunPod setup
I rented the GPU from RunPod by the hour. On a single pod I ran the smoke test, the training, and the evaluation back to back, and deleted the pod when they were done.

<br>

### pod configuration

| Setting | Value | Notes |
|---|---|---|
| GPU | RTX PRO 6000 (96GB) × 1 | bf16 weights are 72GB |
| Billing | On-Demand | |
| Template | A PyTorch image with CUDA 12.8 or later | |
| Container Disk | 150GB | The model weights are 72GB |
| Volume Disk | 30GB | Working folder (`/workspace`) for the data, scripts, adapter, and evaluation results |
| Network Volume | None | The weights are downloaded again each time |
| Port | 22 (SSH) | |
{: .table-auto}

<br>

### Checking the pod

```bash
nvidia-smi
python -c "import torch; print(torch.__version__, torch.version.cuda, torch.cuda.is_available(), torch.cuda.get_device_capability())"
df -h / /workspace
```

If `torch.cuda.is_available()` is `False`, the CUDA version of the PyTorch installed in the template does not match the GPU. In that case it is faster to recreate the pod with a different template than to fix it.

<br>

## Training was too slow
The first time I ran the training, the speed was 370 tokens/s. The training data is 24.7 million tokens, so at that speed 1 epoch takes 18.5 hours.

<br>

### Cause 1. The optimized kernel was silently turned off
A single function that runs on the GPU is called a kernel. For the same computation, the speed can differ several times over depending on how the kernel is written.

The core operation of 30 of the 40 layers of Qwen3.6 (Gated DeltaNet) has two implementations.

- A pure PyTorch implementation, which is slow but runs anywhere.
- A fast GPU-only implementation provided by the `flash-linear-attention` (fla) package.

When transformers cannot load the optimized kernel, it runs the pure PyTorch implementation without raising an error and prints only a one-line warning. That warning was in the training log.

```
`chunk_gated_delta_rule` is falling back to its reference PyTorch implementation
```

The cause was a version mismatch. The latest fla version that `pip install` fetched (0.6.0) did not match the torch 2.8.0 installed in the template.

After downgrading fla to 0.3.2, I confirmed that the speed improved from 370 to 797 tokens/s.

<br>

### Cause 2. The MoE expert computation was a CPU bottleneck
I measured the time to process one example (8,128 tokens) in two ways.

- `time.time()`: measures the time that actually passes from start to finish (wall-clock time).
- `torch.profiler`: the profiler built into PyTorch. It records CPU time and GPU time separately for each operation.

```python
def step():
    loss = train_lora.answer_loss(model, t, p_len, y_id, 1.0)
    loss.backward()
    model.zero_grad(set_to_none=True)

# 1) 2 warmup runs: discarded so that the compile time of the first run is not mixed in
for i in range(2):
    step()

# 2) actual elapsed time of one step: measured with time.time()
torch.cuda.synchronize(); t0 = time.time()
step()
torch.cuda.synchronize(); dt = time.time() - t0        # → 10.2 s

# 3) CPU time and GPU time: measured with the profiler
from torch.profiler import profile, ProfilerActivity
with profile(activities=[ProfilerActivity.CPU, ProfilerActivity.CUDA]) as prof:
    step(); torch.cuda.synchronize()
print(prof.key_averages().table(sort_by="self_cpu_time_total", row_limit=18))    # operations with the most CPU time first
```

`torch.cuda.synchronize()` waits until the GPU has finished all the work it was given. The profiler records every operation executed inside the `with` block. `table()` prints one line per operation with its CPU time, GPU time, and number of calls, and adds at the bottom the totals over all operations (`Self CPU time total`, `Self CUDA time total`).

The results were as follows.

| | Time |
|---|---|
| Actual elapsed time of one `step()` (measured with `time.time()`) | 10.2 s |
| Of that, time the GPU actually spent computing (`Self CUDA time total`) | 3.3 s |
{: .table-auto}

Of the 10.2 seconds, the GPU worked for 3.3 seconds and was idle for the rest. In other words, the GPU is not slow. The CPU is slow at handing work to the GPU.

When you write a single operation such as `a @ b` in PyTorch, Python (the CPU) prepares that operation and throws it to the GPU with "run this kernel". If one kernel does a large amount of work, the preparation cost is negligible. But when very small kernels are thrown tens of thousands of times, the CPU-side cost of preparing and throwing them dominates the total time, and the GPU sits idle waiting for the next piece of work.

The place that throws small pieces of work tens of thousands of times is the MoE expert computation. Sorting the profiler table by CPU time, the top entries are all small operations used in the expert computation.

The default expert implementation in transformers (`eager`) goes through the 256 experts one by one in a Python `for` loop. For each expert it picks out the tokens assigned to that expert and computes only those tokens with a small matrix multiplication. Each pass through the loop throws a few small pieces of work to the GPU.

This loop runs 256 times per layer, and with 40 layers that is 256 × 40 = 10,240 times in one forward. Including backward and the recomputation of gradient checkpointing, it is about 3 times that. Each pass throws a few small pieces of work, so one example ends up throwing close to 100,000 small pieces of work. On top of that, a Python loop uses only one CPU core, so having many cores does not make it faster.

I solved the performance problem by switching the expert implementation to `grouped_mm`. It groups the tokens by expert and handles the 256 matrix multiplications in a single operation. This is the `experts_implementation="grouped_mm"` setting that was passed to `from_pretrained` earlier.

| | eager | grouped_mm |
|---|---|---|
| One example (8,128 tokens) | 10.2 s | 2.5 s |
| GPU time | 3.3 s | 2.4 s |
| Speed | 797 tokens/s | 3,255 tokens/s |
{: .table-auto}

The GPU time is now almost the same as the total time. That means the GPU is working without resting.

<br>

## The main training run

```bash
nohup python train_lora.py --data /workspace/sft --out /workspace/adapter > /workspace/train.log 2>&1 &
tail -f /workspace/train.log
```

| Item | Value |
|---|---|
| Examples / steps | 2,950 / 368 steps (1 epoch) |
| Time | 147 min |
| Throughput | 24.7 million tokens, about 2,800 tokens/s on average |
| Peak memory | 77.1GB |
| Adapter size | 76MB |
{: .table-auto}

| step | 1-50 | 51-100 | 101-150 | 151-200 | 201-250 | 251-300 | 301-368 |
|---|---|---|---|---|---|---|---|
| Average loss | 0.0153 | 0.0075 | 0.0050 | 0.0048 | 0.0038 | 0.0044 | 0.0047 |
{: .table-auto}

The loss flattened out at 0.004 to 0.005 from around step 150. However, most of the loss comes from the format tokens, so this number alone does not tell whether the filter got better.

<br>

# Serving and Results
## Inference with the adapter
The output of training is a 76MB adapter folder. For inference, the original model is loaded first and the adapter is attached on top of it.

```python
model = AutoModelForCausalLM.from_pretrained(args.model, dtype=torch.bfloat16, device_map=device, experts_implementation=config.EXPERTS_IMPLEMENTATION)
if args.adapter:
    from peft import PeftModel

    model = PeftModel.from_pretrained(model, str(args.adapter))
model.eval()
```

The input is built exactly like the `prompt` used in training. The system and user messages are passed with `add_generation_prompt=True` and `enable_thinking=False`, and generation is greedy.

```python
prompt = tok.apply_chat_template(r["messages"][:2], tokenize=True, add_generation_prompt=True, enable_thinking=False, return_dict=False)
ids = torch.tensor(prompt, device=device)[None]
with torch.no_grad():
    out = model.generate(ids, max_new_tokens=config.MAX_NEW_TOKENS, do_sample=False, output_logits=True, return_dict_in_generate=True,
                         pad_token_id=tok.pad_token_id)
```

With `output_logits=True`, the logits at each position are returned along with every generated token. These give the per-document scores.

<br>

## Results
The metric is document-id F1. For each question, precision, recall, and F1 were computed from "the numbers of the correct documents among the candidates" and "the numbers the filter picked".

| | F1 | precision | recall | Exact match | Documents picked |
|---|---|---|---|---|---|
| LoRA | 0.938 | 0.937 | 0.945 | 0.904 | 1.21 |
| Production filter (GEPA prompt) | 0.893 | 0.883 | 0.926 | 0.801 | 1.28 |
{: .table-auto}

The difference between before and after training also shows clearly in a single real output. Below are the per-document scores for a multi-hop question whose correct documents are 1 and 6.

| Document | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |
|---|---|---|---|---|---|---|---|---|---|---|
| Correct | Y | N | N | N | N | Y | N | N | N | N |
| Before training | 0.96 | 0.92 | 0.00 | 0.97 | 0.00 | 1.00 | 0.00 | 1.00 | 0.93 | 0.00 |
| After training | 1.00 | 0.01 | 0.00 | 0.01 | 0.00 | 0.98 | 0.00 | 0.00 | 0.00 | 0.00 |
{: .table-auto}

Before training, the model gives 0.9 or higher to all 6 documents on a similar topic. After training, only the two correct ones remain. This shows that the model learned "how to say N to a document that merely shares the topic".
