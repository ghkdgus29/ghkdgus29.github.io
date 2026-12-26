---
layout: post
author: Hyun 
title: RAG 문서 필터를 LoRA로 파인튜닝하기
date:   2026-12-06 20:52:00 +0900
excerpt: "RAG 챗봇에서 정답 문서를 놓치던 LLM 필터를 LoRA로 파인튜닝해 F1을 높인 과정. 데이터셋 준비부터 학습 루프 구현, 속도 문제 해결까지"
categories:
 - Research
 - LoRA
 - RAG
lang: kr
lang_ref: /Fine-Tuning-a-RAG-Document-Filter-with-LoRA-EN/
---

# 들어가며
ERP 매뉴얼을 근거로 답하는 RAG 챗봇의 답변 품질을 개선하는 작업을 했다. 파이프라인을 단계별로 살펴보니, 검색된 문서 중 답변에 쓸 것을 골라내는 LLM 필터가 정답 문서를 많이 놓치고 있었다. 처음에는 프롬프트 튜닝으로 정확도를 높이려 했지만 성능의 한계에 부딪혔고, 결국 필터를 파인튜닝하기로 결정했다.

이 글에서는 필터 모델인 Qwen3.6-35B-A3B를 LoRA로 파인튜닝해서, 필터의 문서 id 기준 F1을 끌어올린 과정을 다룬다.

<br>

# LLM 필터의 문제
ERP 매뉴얼을 답변 근거로 쓰는 RAG 챗봇의 검색 파이프라인은 다음과 같다.

![RAG 챗봇의 검색 파이프라인](/assets/images/posts/261130.png)

먼저 어느 단계에서 정답을 놓치는지 알아보기 위해, 단계마다 "정답 문서가 아직 남아 있는 비율(recall)"을 쟀다.

| 단계 | 남은 문서 수 | recall | precision |
|---|---|---|---|
| dense 상위 20개 합집합 | 34.0 | 0.951 | 0.039 |
| reranker 후 상위 10개 | 10.0 | 0.941 | 0.112 |
| LLM 필터 (프롬프트 튜닝 전) | 1.89 | 0.895 | 0.680 |
| LLM 필터 (GEPA로 프롬프트 튜닝) | 1.33 | 0.873 | 0.840 |
{: .table-auto}

dense 검색부터 reranker 상위 10개까지는 recall이 0.9를 넘는다. 정답 손실이 주로 LLM 필터 단계에서 생김을 알 수 있다.

<br>

필터가 틀리면 답변도 같이 틀린다. 필터 결과별로 답변의 factual correctness(FC)를 재 보면, 필터가 정확할수록 답변도 정확해지는 것을 볼 수 있다.

| 필터 결과 | 답변 FC |
|---|---|
| 정답 없이 다른 문서를 고름 | 0.322 |
| 정답을 포함하여 다른 문서를 더 고름 | 0.601 |
| 정답을 정확히 고름 (oracle) | 0.897 |
{: .table-auto}


<br>

필터를 고치기 위해 먼저 시도한 것은 프롬프트 튜닝이었다. 필터 프롬프트를 DSPy의 GEPA로 최적화했더니 precision은 0.680에서 0.840으로 올랐지만, recall은 0.895에서 0.873으로 오히려 조금 떨어졌다. 프롬프트를 고치는 것만으로는 정답을 놓치는 문제가 풀리지 않았다.

그래서 필터 모델 자체를 파인튜닝하기로 했다. 이유는 두 가지다.

첫째, LLM 필터는 답변 생성 같은 open question과 달리 정답 문서가 정해져 있어 정확하게 채점할 수 있는 closed question이다. 그래서 데이터셋을 만들기도 쉽고 파인튜닝하기도 쉽겠다고 생각했다.

둘째, 프롬프트로는 더 가르칠 방법이 마땅치 않았다. 필터가 틀리는 지점은 비슷한 문서 사이의 미묘한 구분인데, 이런 구분은 규칙으로 적어 주기보다 예시로 보여 줘야 한다. 하지만 후보 문서 10개가 통째로 들어가는 예시 하나가 8천 토큰이 넘어서, 프롬프트에 넣을 수 있는 예시는 몇 개가 한계다. 반면, 파인튜닝은 수천 개의 예시를 가중치에 담을 수 있다.

<br>

# 데이터셋 준비
필터를 학습하려면 질문, 후보 문서 10개, 문서별 정답 여부가 필요하다. 학습 데이터는 LLM을 이용해 생성했다.

<br>

## 질문 생성
매뉴얼 문서 하나를 LLM에게 주고 "이 문서로 답할 수 있는 사용자 질문"을 만들게 한다. 그러면 해당 문서가 곧 그 질문의 정답 문서가 된다.

매뉴얼 문서 1,670개 중 테스트셋 정답 문서 221개를 뺀 1,449개를 사용했고, single-hop 질문은 문서 1,449개에서 2문항씩, multi-hop 질문은 임베딩 코사인 유사도가 0.55~0.85인 두 문서를 엮은 문서 쌍 1,200개에서 1문항씩 만들었다. 다만 두 문서의 유사도가 높더라도, 의미 있게 엮는 질문을 만들 수 없다고 LLM이 판단하면 질문을 만들지 않게 했다. 질문마다 페르소나 3종 × 스타일 4종 × 길이 3종을 무작위로 배정했고, 이렇게 해서 질문 3,883개(single 2,898 / multi 985)를 얻었다.

질문을 만들면서 신경 쓴 점은 세 가지다.

- 평가 누출 방지: 테스트셋의 정답 문서는 학습 데이터의 출처 문서로 쓰지 않았다.
- multi-hop 질문: single-hop만 학습하면 모델이 정답을 하나만 고르는 쪽으로 치우칠 것 같아서, 문서 두 개를 엮어야 답할 수 있는 질문도 만들었다.
- 사용자 말투: 오타나 구어체가 섞인 질문, 키워드만 나열하는 질문도 생성해서 데이터에 포함했다.

<br>

## 문서 후보 만들기
생성한 질문마다 운영 중인 에이전트와 똑같은 구조의 retrieval을 돌려 문서 후보 10개를 뽑았다. 무작위로 고른 문서 9개를 오답으로 넣으면 문제가 너무 쉬워지기 때문이다. 실제 검색을 돌리면 정답과 비슷한 문서들이 후보에 들어오기 때문에, 서비스에서 실제로 마주치는, 비슷하지만 내용이 다른 문서들을 구별해야 하는 후보군을 만들 수 있다.

<br>

## 학습 데이터 형식
예시 하나는 chat template에 넣을 메시지 세 개(system, user, assistant)로 만든다.

```
[system]
당신은 ERP 매뉴얼 챗봇의 검색 결과 심사자입니다. 사용자 질문과 검색된 문서 후보가 번호와 함께 주어집니다.
문서마다 질문에 답하는 데 필요한 문서인지 판단해, 필요하면 Y, 아니면 N을 씁니다.
- 질문이 묻는 메뉴·화면·절차의 답이 본문에 직접 들어 있는 문서만 Y입니다. 주제만 같은 문서는 N입니다.
- 질문이 여러 가지를 물으면 각각에 답하는 문서를 모두 Y로 합니다.
출력은 문서 번호 순서대로 한 줄에 하나씩 "[번호] Y" 또는 "[번호] N"만 씁니다.

[user]
질문: (사용자 질문)

문서 후보:
[1] (제목과 본문)
[2] (제목과 본문)
...
[10] (제목과 본문)

[assistant]
[1] N
[2] Y
[3] N
...
[10] N
```

정답 문서 번호를 나열하는 대신 문서마다 한 줄씩 Y/N을 출력하게 한 이유는, 문서별 판단에 대한 확신을 점수로 얻기 위해서다. 줄마다 Y/N 자리가 하나씩 있으므로, 그 자리에서 모델이 Y를 생성할 확률을 그 문서의 점수로 쓸 수 있다. 번호를 나열하는 형식에서는 문서별 확률을 깔끔하게 얻기 어렵다.

<br>

## 만들어진 데이터셋의 특징
- 정답 문서가 후보 10개 안에 모두 들어 있는 문항만 학습 데이터로 썼다.

| split | 문항 (single / multi) | Y / N 라벨 수 | 토큰 중앙값 / 최대 | 합계 |
|---|---|---|---|---|
| train | 2,950 (2,447 / 503) | 3,453 / 26,047 | 8,308 / 13,649 | 24.7M |
| val | 303 (268 / 35) | 338 / 2,692 | 8,478 / 13,302 | 2.6M |
| test | 300 (240 / 60) | 343 / 2,657 | 8,432 / 12,770 | 2.5M |
{: .table-auto}

- 예시 하나가 8천~1만 4천 토큰이다. 문서 10개의 본문이 통째로 들어가기 때문이다.

- 라벨의 88%가 N이다. 
전부 N이라고 답해도 88%를 맞히므로, 모델이 "웬만하면 N" 쪽으로 기울 위험이 있다. 그래서 성능이 떨어질 경우에 대비해 Y 토큰의 loss를 몇 배로 세는 옵션(`--y-weight`)을 두었다.

다만 실제 서비스에서도 정답은 후보 10개 중 1~2개이므로 이 비율이 곧 실제 분포다. 그래서 가중치 없이 먼저 학습하고, 평가를 통해 가중치가 필요한지 판단하기로 했다. 결론부터 말하면 가중치 없이도 성능이 잘 나왔다.

<br>

# 학습 루프 구현
학습 스크립트 `train_lora.py`의 전체 코드는 아래와 같다. 이어지는 절에서는 이 스크립트를 부분별로 따라가며, 이해하는 데 필요한 배경 지식을 함께 정리한다.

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
    assert full[: len(prompt)] == prompt, "생성 프롬프트가 전체 시퀀스의 앞부분과 다르다"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)


def answer_loss(model, ids: torch.Tensor, p_len: int, y_id: int, y_weight: float, n_pad: int = 0) -> torch.Tensor:
    """답 토큰(위치 P..L-1)에만 cross-entropy. 토큰 t는 위치 t-1의 logits가 예측하므로 위치 P-1..L-2의 logits만 계산한다.
    ids 뒤에 pad 토큰 n_pad개가 붙어 있으면(길이 L+n_pad) 그만큼 더 계산해 앞 A개만 쓴다 - 인과 모델이라 뒤의 pad는 앞 위치에 영향을 주지 않는다."""
    n_answer = ids.shape[1] - n_pad - p_len
    out = model(input_ids=ids, logits_to_keep=n_answer + 1 + n_pad, use_cache=False)
    logits = out.logits[0, :n_answer].float()  # 위치 P-1 .. L-2
    targets = ids[0, p_len : p_len + n_answer]  # 토큰 P .. L-1
    ce = F.cross_entropy(logits, targets, reduction="none")
    weight = torch.where(targets == y_id, torch.tensor(y_weight, device=ce.device), torch.tensor(1.0, device=ce.device))
    return (ce * weight).sum() / weight.sum()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=config.BASE_MODEL)
    ap.add_argument("--data", type=Path, default=config.SFT_DIR, help="train.jsonl이 있는 폴더")
    ap.add_argument("--out", type=Path, required=True, help="어댑터 저장 폴더")
    ap.add_argument("--lora-experts", action="store_true", help="expert 3차원 파라미터에도 LoRA(PEFT target_parameters)")
    ap.add_argument("--y-weight", type=float, default=1.0, help="' Y' 토큰의 loss 가중치(1 = 없음)")
    ap.add_argument("--lr", type=float, default=config.LEARNING_RATE)
    ap.add_argument("--accum", type=int, default=config.GRAD_ACCUM)
    ap.add_argument("--max-steps", type=int, help="optimizer step 수 제한(스모크 테스트)")
    ap.add_argument("--limit", type=int, help="앞에서부터 이 개수의 예시만")
    ap.add_argument("--save-every", type=int, default=50, help="optimizer step마다 어댑터 저장")
    ap.add_argument("--seed", type=int, default=config.SEED)
    args = ap.parse_args()

    from peft import LoraConfig, get_peft_model
    from transformers import AutoModelForCausalLM, AutoTokenizer

    device = pick_device()
    tok = AutoTokenizer.from_pretrained(args.model)
    y_id = tok.encode(" Y", add_special_tokens=False)
    assert len(y_id) == 1, f"' Y'가 토큰 하나가 아니다: {y_id}"
    y_id = y_id[0]
    assert tok.pad_token_id is not None, "pad 토큰이 없다 (PAD_MULTIPLE 패딩에 필요)"

    rows = load_jsonl(args.data / "train.jsonl")[: args.limit]
    examples = [encode(tok, r["messages"]) for r in rows]
    lengths = [len(ids) for ids, _ in examples]
    print(f"예시 {len(examples)}개 | 토큰 중앙값 {sorted(lengths)[len(lengths) // 2]} 최대 {max(lengths)} | device {device}")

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
    print(f"optimizer step {total_steps}개 (warmup {warmup}), accum {args.accum}, lr {args.lr}, y_weight {args.y_weight}, lora_experts {args.lora_experts}")

    order = list(range(len(examples)))
    random.Random(args.seed).shuffle(order)
    model.train()
    args.out.mkdir(parents=True, exist_ok=True)
    log = (args.out / "train_log.jsonl").open("a", encoding="utf-8")
    t0, tokens, losses, opt_step = time.time(), 0, [], 0
    for i, idx in enumerate(order[: total_steps * args.accum]):
        ids, p_len = examples[idx]
        n_pad = (-len(ids)) % config.PAD_MULTIPLE  # 길이를 PAD_MULTIPLE의 배수로 (config 참고: 길이마다 커널을 다시 컴파일하는 비용을 줄인다)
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
    print(f"저장: {args.out} | 총 {tokens} 토큰, {(time.time() - t0) / 60:.1f}분")


if __name__ == "__main__":
    main()
```

<br>

## LLM은 다음 토큰 분류기
LLM은 입력 토큰들을 바탕으로 "다음에 올 토큰"을 어휘 전체 중에서 고른다. Qwen3.6의 어휘는 248,320개이므로, 클래스가 248,320개인 분류 문제를 푸는 셈이다. LLM의 구조는 아래와 같이 간단하게 표현할 수 있다.

![input_ids에서 probs까지 텐서 모양으로 본 LLM의 구조](/assets/images/posts/261130-2.png)

여기서 기억할 것은 위치 `n-1`의 logits가 토큰 `n`을 예측한다는 점이다.

또한 학습할 때는 토큰을 하나씩 생성하지 않는다. 정답 문장을 통째로 넣고 forward를 한 번 해서, 각 위치의 logits가 그다음 토큰(정답)을 얼마나 잘 맞혔는지를 모든 위치에서 동시에 잰다. 이 방식을 teacher forcing이라고 한다.

필터 학습(SFT, supervised fine-tuning)에는 여기에 조건이 하나 붙는다. 입력의 앞부분(지시문, 질문, 문서 10개)은 모델이 읽기만 하는 프롬프트이고, 뒷부분(`[1] N\n[2] Y ...`)만 모델이 배워야 하는 답이다. 따라서 loss는 답 토큰을 예측하는 위치에서만 계산하고, 프롬프트 부분은 계산에서 뺀다. 실제 데이터는 프롬프트가 약 8,300토큰이고 답이 약 52토큰이라서, 프롬프트까지 포함해 loss를 계산하면 학습의 99%가 "매뉴얼 본문의 다음 글자 맞히기"가 되어 버린다.

정리하면 학습 코드가 할 일은 다음과 같다.

1. 메시지를 토큰으로 바꾸고, 어디서부터가 답인지 경계를 구한다 → `encode()`
2. 답 토큰 위치에서만 loss를 계산한다 → `answer_loss()`
3. 그 loss를 줄이는 방향으로 파라미터를 고친다. 단, 35B 전체가 아니라 LoRA 파라미터만 고친다 → `main()`

<br>

## `encode()`
`encode()`는 메시지를 토큰으로 바꾸고, 프롬프트와 답의 경계를 구한다.

```python
def encode(tok, messages: list[dict]) -> tuple[list[int], int]:
    kw = dict(tokenize=True, enable_thinking=False, return_dict=False)
    full = tok.apply_chat_template(messages, **kw)
    prompt = tok.apply_chat_template(messages[:2], add_generation_prompt=True, **kw)
    assert full[: len(prompt)] == prompt, "생성 프롬프트가 전체 시퀀스의 앞부분과 다르다"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)
```

<br>

### chat template

```python
    full = tok.apply_chat_template(messages, **kw)
```

LLM은 한 줄로 이어진 텍스트만 입력으로 받기 때문에, system, user, assistant로 나뉜 메시지 목록을 그대로 넣을 수 없다. 그래서 토크나이저에 들어 있는 chat template이 메시지 목록을 하나의 긴 텍스트로 변환한다. Qwen 템플릿은 메시지 하나를 `<|im_start|>역할\n내용<|im_end|>\n` 형식으로 감싸고, 이것을 순서대로 이어 붙인다.

```
<|im_start|>system
당신은 ERP 매뉴얼 챗봇의 검색 결과 심사자입니다. ...<|im_end|>
<|im_start|>user
질문: ...

문서 후보:
[1] ...<|im_end|>
<|im_start|>assistant
<think>

</think>

[1] N
[2] Y
...
[10] N<|im_end|>
```

`<|im_start|>`와 `<|im_end|>`는 각각 토큰 하나짜리 특수 토큰이다. 이 중 `<|im_end|>`는 생성 종료(eos) 토큰이기도 해서, 모델이 이것을 내면 생성이 멈춘다.

`enable_thinking=False`는 Qwen3의 thinking(추론) 기능을 끈다는 뜻이다. assistant 차례 앞에 빈 `<think>\n\n</think>\n\n` 블록을 넣는 것과 같다. 서비스의 필터는 thinking을 끄고 사용하므로 학습 데이터도 같은 모양으로 만든다.

`return_dict=False`는 토큰 id 리스트를 그대로 받겠다는 뜻이다. 이 값을 주지 않으면 기본으로 dict 모양의 객체를 반환한다.

<br>

### answer 토큰 찾기

```python
    full = tok.apply_chat_template(messages, **kw)
    prompt = tok.apply_chat_template(messages[:2], add_generation_prompt=True, **kw)
    assert full[: len(prompt)] == prompt, "생성 프롬프트가 전체 시퀀스의 앞부분과 다르다"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)
```

loss를 답에만 걸려면 토큰 시퀀스의 어디서부터가 답인지 알아야 한다. 이를 위해 토큰 시퀀스를 두 벌 만든다. `full`은 system, user, assistant(답)까지 전부 넣은 것이고, `prompt`는 system과 user까지만 넣고 `add_generation_prompt=True`를 준 것이다.

`add_generation_prompt=True`를 주면 끝에 assistant 차례의 머리말인 `<|im_start|>assistant\n<think>\n\n</think>\n\n`가 붙는다. 텍스트가 assistant의 답이 시작되는 자리에서 끝나므로, 모델은 그 뒤를 이어서 답을 생성하게 된다. 서비스에서 모델을 호출할 때 넣는 입력이 바로 이 `prompt`다.

![prompt와 full 토큰 시퀀스의 비교. 앞부분이 같으므로 P = len(prompt)가 답의 시작 위치가 된다](/assets/images/posts/261130-3.png)


그런데 `full`의 앞부분이 `prompt`와 같다는 것은 항상 보장되지 않는다. 템플릿 작성자가 "assistant 메시지 앞에 붙이는 머리말"과 "`add_generation_prompt=True`일 때 끝에 붙이는 머리말"을 글자 단위로 같게 짜 놓았을 때만 성립한다. 그래서 assert로 둘이 완전히 같은지 확인한다.

마지막으로, 모델은 `<|im_end|>`에서 멈추므로 그 뒤는 배울 필요가 없다. 마지막 `<|im_end|>`의 위치 `end`를 찾아 `full[: end + 1]`까지만 쓴다.

<br>

## `answer_loss()`: 답 토큰에만 cross-entropy

```python
def answer_loss(model, ids: torch.Tensor, p_len: int, y_id: int, y_weight: float, n_pad: int = 0) -> torch.Tensor:
    n_answer = ids.shape[1] - n_pad - p_len
    out = model(input_ids=ids, logits_to_keep=n_answer + 1 + n_pad, use_cache=False)
    logits = out.logits[0, :n_answer].float()  # 위치 P-1 .. L-2
    targets = ids[0, p_len : p_len + n_answer]  # 토큰 P .. L-1
    ce = F.cross_entropy(logits, targets, reduction="none")
    weight = torch.where(targets == y_id, torch.tensor(y_weight, device=ce.device), torch.tensor(1.0, device=ce.device))
    return (ce * weight).sum() / weight.sum()
```

<br>

### cross-entropy = -log P(정답)

```python
    ce = F.cross_entropy(logits, targets, reduction="none")
```

분류 문제의 loss는 "정답 클래스에 준 확률이 1에 얼마나 가까운가"를 잰다. 계산은 세 단계다.

1. 모델이 클래스마다 점수(logits)를 낸다.
2. softmax로 점수를 합이 1인 확률로 바꾼다: `exp(점수) / exp(점수)의 합`
3. 정답 클래스의 확률에 `-log`를 취한다.

클래스 3개짜리로 직접 계산해 보자. logits가 `[3, 1.5, 0]`이라면 다음과 같다.

```
exp        = [20.09, 4.48, 1.00]     합 25.57
softmax    = [0.7856, 0.1753, 0.0391]

정답이 0번이면  loss = -log 0.7856 = 0.24
정답이 2번이면  loss = -log 0.0391 = 3.24
```

정답 클래스에 높은 확률을 줬으면 loss가 작고, 낮은 확률을 줬으면 loss가 크다.

`F.cross_entropy(logits, targets)`는 위의 세 단계를 한 번에 계산한다. 이때, `reduction="none"`을 주면 토큰 전체의 평균을 내지 않고, 토큰별 값을 벡터로 돌려준다.

<br>

### 한 칸 어긋난 짝

```python
    logits = out.logits[0, :n_answer].float()  # 위치 P-1 .. L-2
    targets = ids[0, p_len : p_len + n_answer]  # 토큰 P .. L-1
```
> logits는 모델의 예측, targets는 정답

전체 길이를 L, 프롬프트 길이를 P, 답 토큰 수를 A라고 하자(L = P + A). 답 토큰은 `P .. L-1`번이다. 그리고 토큰 `t`를 예측하는 것은 위치 `t-1`의 logits이므로, 필요한 logits는 위치 `P-1 .. L-2`다. 예측과 정답이 한 칸씩 어긋나 짝을 이룬다.

![위치 P-1부터 L-2까지의 logits가 토큰 P부터 L-1까지를 예측한다](/assets/images/posts/261130-4.png)

<br>

### GPU 메모리 아끼기

```python
    out = model(input_ids=ids, logits_to_keep=n_answer + 1 + n_pad, use_cache=False)
```

logits의 크기는 `[1, L, 어휘]`다. 가장 긴 예시는 13,649토큰이므로 계산해 보면 다음과 같다.

```
13,649 토큰 × 248,320 어휘 × 4바이트(fp32) ≈ 13.5GB
```

예시 하나를 forward할 때마다 13.5GB짜리 텐서가 생긴다는 뜻이다. 이 텐서가 loss 계산과 backward 과정에서 몇 벌 더 복사되므로 가중치만 72GB를 쓰는 96GB GPU에서는 감당할 수 없다.

그런데 사실 loss에 필요한 것은 답 위치 약 52개뿐이다. `logits_to_keep=n`을 통해 마지막 n개 위치에서만 lm_head를 계산할 수 있다. 모델은 여전히 전체 길이를 처리하지만, hidden 벡터를 어휘 점수로 바꾸는 마지막 단계만 끝의 n개 위치에서 한다. `n_answer + 1`을 주면 위치 `P-1 .. L-1`의 logits가 나오고, 그중 앞 `n_answer`개(위치 `P-1 .. L-2`)를 쓴다. 계산하는 위치가 약 53개로 줄어서 logits는 약 53MB가 된다.

`use_cache=False`는 생성용 KV 캐시를 메모리에 만들지 않게 한다. KV 캐시는 추론을 빠르게 하는 장치라서 학습에는 필요 없다.

<br>

### Y 가중치

```python
weight = torch.where(targets == y_id, y_weight, 1.0)
return (ce * weight).sum() / weight.sum()
```

`torch.where(조건, a, b)`는 조건이 참인 칸에 a를, 거짓인 칸에 b를 넣는다. 여기서는 정답이 `" Y"` 토큰인 칸에만 `y_weight`를 넣고 나머지는 1로 둔다.

예를 들어 토큰 4개(Y, N, N, Y)의 loss가 `[0.5, 0.1, 0.2, 0.4]`이고 `y_weight = 3`이면 다음과 같다.

```
ce     = [0.5, 0.1, 0.2, 0.4]
weight = [ 3 ,  1 ,  1 ,  3 ]
loss   = (0.5×3 + 0.1×1 + 0.2×1 + 0.4×3) / (3+1+1+3) = 3.0 / 8 = 0.375
```

보통의 평균이면 0.3인데, Y에 가중치 3을 주면 0.375가 된다. Y를 놓치는 쪽이 더 큰 loss를 내게 되는 것이다. 본 학습에서는 먼저 1로 두고 수치가 개선되지 않으면 Y 가중치를 높이려 했는데, 수치가 잘 나와서 실제로 가중치를 다르게 주지는 않았다.


<br>

## 토크나이저와 데이터 읽기

```python
device = pick_device()
tok = AutoTokenizer.from_pretrained(args.model)
y_id = tok.encode(" Y", add_special_tokens=False)
assert len(y_id) == 1, f"' Y'가 토큰 하나가 아니다: {y_id}"
y_id = y_id[0]
assert tok.pad_token_id is not None, "pad 토큰이 없다 (PAD_MULTIPLE 패딩에 필요)"

rows = load_jsonl(args.data / "train.jsonl")[: args.limit]
examples = [encode(tok, r["messages"]) for r in rows]
```

`[1] Y`를 토큰으로 쪼개면 `[`, `1`, `]`, `" Y"`가 된다. 공백이 붙은 `" Y"`와 공백이 없는 `"Y"`는 사전에서 번호가 다른 별개의 토큰이므로, 답에 실제로 나오는 `" Y"`의 id를 구해 둔다. 인코딩할 때 `add_special_tokens=False`를 주면 문장 시작이나 문장 끝처럼 글자가 아닌 경계를 표시하는 특수 토큰을 붙이지 않는다.

데이터 2,950개는 시작할 때 전부 토큰화해서 메모리에 올려 둔다.

<br>

## 모델 읽기와 메모리 설정

```python
model = AutoModelForCausalLM.from_pretrained(args.model, dtype=torch.bfloat16, device_map=device, experts_implementation=config.EXPERTS_IMPLEMENTATION)
model.config.use_cache = False
model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
model.enable_input_require_grads()
```

`dtype=torch.bfloat16`은 파라미터 하나를 2바이트로 올린다는 뜻이다(35B × 2바이트 ≈ 72GB). fp32(4바이트)였다면 가중치만 140GB라서 96GB GPU에 올라가지 않는다.

`device_map=device`는 모델 전체를 GPU 한 장에 올린다.

`experts_implementation`은 MoE expert를 계산하는 방식을 고르는 인자다. 기본값은 expert를 하나씩 차례로 계산하는 `eager`인데, 본 학습에서는 `grouped_mm`으로 정했다(`config.EXPERTS_IMPLEMENTATION = "grouped_mm"`). 이렇게 바꾼 이유는 [원인 2](#원인-2-moe-expert-계산이-cpu-병목이었다)에서 설명한다.

<br>

### gradient checkpointing

```python
model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
```

GPU 메모리 96GB 중 가중치가 72GB를 차지하므로, 학습에 쓸 수 있는 여유는 24GB쯤이다. 그런데 학습 중에는 가중치 말고도 forward에서 계산한 중간값들을 메모리에 쌓아 둬야 한다. 그러나, 입력이 13k 토큰처럼 길면 이 중간값들이 남은 24GB를 넘는다. gradient checkpointing은 이 중간값의 저장량을 줄여서, 남은 메모리 안에서 학습할 수 있게 해 준다.

학습은 forward(입력 → loss)와 backward(loss → 각 파라미터의 기울기) 두 단계로 이루어진다. backward는 연산을 거꾸로 거슬러 내려오는데, 어떤 연산의 가중치 기울기를 구하려면 forward 때 연산에 들어왔던 값이 필요하다.

숫자 하나짜리 예시로 보자. 한 층 안에 곱셈 연산이 두 개 있고, 층의 입력은 $$x = 2$$, 가중치는 $$w_1 = 3$$, $$w_2 = 0.5$$, 정답은 1이라고 하자.

Forward

| 단계 | 계산 | 결과 |
|---|---|---|
| 연산 1 | $$h = w_1 \times x = 3 \times 2$$ | $$h = 6$$ |
| 연산 2 | $$y = w_2 \times h = 0.5 \times 6$$ | $$y = 3$$ |
| loss | $$L = (y - 1)^2 = 2^2$$ | $$L = 4$$ |
{: .table-auto}

Backward

미분할 식은 $$L = (y - 1)^2$$, $$y = w_2 \times h$$, $$h = w_1 \times x$$다. backward의 목표는 이 식을 각 가중치로 미분한 $$\partial L / \partial w_2$$, $$\partial L / \partial w_1$$을 구하는 것이다. 식이 겹겹이 싸여 있으므로 연쇄법칙(바깥 미분 × 안쪽 미분)으로 바깥(loss)부터 한 겹씩 벗긴다.

| 연쇄법칙 | 계산 | 필요한 forward 값 |
|---|---|---|
| $$\dfrac{\partial L}{\partial y} = 2(y - 1)$$ | $$2 \times (3 - 1) = 4$$ | $$y = 3$$ |
| $$\dfrac{\partial L}{\partial w_2} = \dfrac{\partial L}{\partial y} \times \dfrac{\partial y}{\partial w_2} = \dfrac{\partial L}{\partial y} \times h$$ | $$4 \times 6 = 24$$ | $$h = 6$$ |
| $$\dfrac{\partial L}{\partial h} = \dfrac{\partial L}{\partial y} \times \dfrac{\partial y}{\partial h} = \dfrac{\partial L}{\partial y} \times w_2$$ | $$4 \times 0.5 = 2$$ | |
| $$\dfrac{\partial L}{\partial w_1} = \dfrac{\partial L}{\partial h} \times \dfrac{\partial h}{\partial w_1} = \dfrac{\partial L}{\partial h} \times x$$ | $$2 \times 2 = 4$$ | $$x = 2$$ |
{: .table-auto}

$$w_2$$의 기울기를 구하는 순간 $$h = 6$$이 필요하다. 그래서 보통은 forward를 하면서 모든 연산의 입력값(중간값, activation)을 전부 메모리에 남겨 두고 backward 때 꺼내 쓴다. 예시에서는 층의 입력 $$x$$와 층 안쪽 중간값 $$h$$가 둘 다 저장 대상이다.

실제 모델에서 이 중간값은 숫자 하나가 아니라 `[토큰 수, hidden 크기]`짜리 텐서이고, 한 층 안에도 연산이 여러 개 있다. 그래서 저장할 양이 `층 수 × 층당 연산 수 × 토큰 수 × hidden 크기`에 비례하고, 토큰이 13,000개면 가중치보다 훨씬 커진다.

gradient checkpointing은 각 층의 입력만 남기고 층 안쪽의 중간값은 버린다. backward가 그 층에 도달하면, 남겨 둔 입력으로 그 층의 forward를 다시 한 번 계산해 중간값을 복원하고, 쓰고 나서 바로 버린다. 위 예시로 보면 층의 입력인 $$x = 2$$만 남기고 층 안쪽 값인 $$h = 6$$은 버렸다가, backward 때 $$x$$와 $$w_1$$로 $$h$$를 다시 계산하는 식이다. 메모리를 시간과 맞바꾸는 장치인 셈이다.

checkpointing을 켜는 것은 `gradient_checkpointing_enable()`이다. `use_reentrant`는 PyTorch의 checkpointing 구현 두 가지 중 어느 것을 쓸지 고른다. 두 구현 모두 메모리는 똑같이 절약하고, 차이는 LoRA 가중치의 기울기가 계산되는 조건에 있다.

| | 옛 구현 (`use_reentrant=True`) | 새 구현 (`use_reentrant=False`) |
|---|---|---|
| 메모리 절약 | 됨 | 됨 |
| 층 안쪽의 기울기를 계산할지 정하는 기준 | 층 입력에 기울기 계산 표시(`requires_grad=True`)가 있는지만 본다 | 층 안쪽에 학습 대상(LoRA 가중치)이 있는지도 본다 |
| 층 입력에 기울기 계산 표시가 없을 때 (`requires_grad=False`) | 층 안쪽의 기울기를 계산하지 않는다. LoRA 가중치가 학습되지 않음 | LoRA 가중치의 기울기가 정상적으로 계산됨 |
| `enable_input_require_grads()` | 필요 | 없어도 됨 |
{: .table-auto}

<br>

## LoRA 붙이기

```python
lora = LoraConfig(r=config.LORA_R, lora_alpha=config.LORA_ALPHA, lora_dropout=0.0, task_type="CAUSAL_LM",
                  target_modules=config.LORA_TARGET_MODULES, target_parameters=config.LORA_TARGET_PARAMETERS if args.lora_experts else None)
model = get_peft_model(model, lora)
model.print_trainable_parameters()

params = [p for p in model.parameters() if p.requires_grad]
```

<br>

### 전체를 학습하지 않는 이유 
학습하는 파라미터 하나마다 가중치 외에 값 3개가 더 필요하다. 기울기 1개와, Adam이 파라미터마다 기억하는 상태 2개(최근 기울기의 평균, 최근 기울기 제곱의 평균)다. Adam은 [optimizer](#optimizer) 절에서 자세히 설명한다. 세 값 모두 가중치와 같은 크기의 텐서이므로, fp32로 파라미터당 4바이트 × 3 = 12바이트가 든다. 35B × 12바이트 = 420GB다. 가중치만 겨우 들어가는 96GB GPU에서는 불가능하다.

<br>

### LoRA의 원리
LoRA(Low-Rank Adaptation)는 선형층 $$y = Wx$$의 $$W$$를 고정하고, 옆에 작은 행렬 두 개를 붙여 보정값을 더한다.

$$
y = Wx + \frac{\alpha}{r} B(Ax) = \left(W + \frac{\alpha}{r} BA\right) x
$$

$$W$$가 $$2048 \times 1024$$라면 $$A$$는 $$r \times 1024$$, $$B$$는 $$2048 \times r$$이다. $$r = 16$$이면 $$A$$와 $$B$$의 파라미터 수는 $$W$$의 2~3%다. 학습하는 것은 이 $$A$$와 $$B$$뿐이다.

$$B$$는 0으로 시작한다. 그러면 학습 전에는 보정값이 정확히 0이라서 원래 모델과 출력이 완전히 같다. 반면 $$A$$는 작은 난수로 시작한다. 둘 다 0이면 기울기도 둘 다 0이 되어 학습이 시작되지 않기 때문이다.

$$W$$를 건드리지 않았는데도 출력은 가중치를 $$W + \Delta W$$로 고친 모델과 같다. 파인튜닝은 결국 $$W$$를 $$W + \Delta W$$로 바꾸는 일이고, LoRA는 그 $$\Delta W$$를 $$BA$$ 꼴로 제한한 것이다. 이렇게 얇은 행렬 두 개의 곱으로 쓸 수 있는 행렬을 랭크가 낮은(low-rank) 행렬이라고 한다.

<br>

#### 낮은 랭크란
랭크(rank)는 행렬이 출력을 만들 수 있는 서로 다른 방향의 개수다. $$BA$$에서는 두 행렬이 맞닿는 폭 $$r$$이 곧 랭크다. $$r$$이 작을수록 출력이 움직일 수 있는 방향이 적고, 필요한 숫자도 적다.

$$r = 1$$이고 입력과 출력이 3칸이라고 해 보자.

![r = 1인 LoRA 예시. A가 입력 3칸을 숫자 하나로 줄이고 B가 그 숫자를 출력 3칸으로 펼친다](/assets/images/posts/261130-5.png)

$$A$$는 입력에서 무엇을 볼지를 결정한다. 여기서는 첫 칸과 셋째 칸을 보고 둘째 칸은 무시한다. $$B$$는 출력을 어떻게 바꿀지를 결정한다.

| 입력 $$x$$ | $$Ax$$ | 보정값 $$B(Ax)$$ |
|---|---|---|
| $$[3, 5, 1]$$ | $$5$$ | $$[5, 10, 15]$$ |
| $$[1, 0, 0]$$ | $$1$$ | $$[1, 2, 3]$$ |
| $$[0, 9, 0]$$ | $$0$$ | $$[0, 0, 0]$$ |
{: .table-auto}

보정값은 어떤 입력이 들어오든 $$[1, 2, 3]$$에 숫자 하나를 곱한 꼴이다. 출력이 움직일 수 있는 방향이 $$[1, 2, 3]$$ 하나뿐이므로 랭크가 1이다. $$r = 16$$이면 랭크는 16이 된다.

사전학습된 모델은 이미 언어와 지식을 갖고 있다. 그래서 새 작업에 맞추는 데 필요한 변화는 소수의 방향을 조정하는 것으로 충분하다.

<br>

### `LoraConfig`의 값들

```python
lora = LoraConfig(r=config.LORA_R, lora_alpha=config.LORA_ALPHA, lora_dropout=0.0, task_type="CAUSAL_LM",
                  target_modules=config.LORA_TARGET_MODULES, target_parameters=config.LORA_TARGET_PARAMETERS if args.lora_experts else None)
```

| 인자 | 값 | 뜻 |
|---|---|---|
| `r` | 16 | 보정 경로의 폭. 파라미터 수가 r에 비례한다. Y/N 판단은 어려운 작업이 아니라고 보고 고른 보수적인 값 |
| `lora_alpha` | 32 | 보정값에 곱하는 배율은 `alpha / r` = 2. `alpha = 2r`이 관례 |
| `lora_dropout` | 0.0 | 학습 중 LoRA 경로의 입력 일부를 무작위로 0으로 만드는 과적합 방지 장치. 1 epoch만 돌아 과적합 여지가 작아 0 |
| `task_type` | `"CAUSAL_LM"` | 다음 토큰 예측 모델이라는 표시 |
| `target_modules` | 이름 10개 | LoRA를 붙일 선형층의 이름 |
{: .table-auto}

<br>

### `target_modules`
모델 안에는 `y = W x`를 계산하는 선형층(`nn.Linear`)이 수백 개 있고, 각각 이름이 있다. 예를 들어 `model.layers.0.self_attn.q_proj`는 0번 층의 attention 안에 있는 `q_proj`다. `target_modules`에 이름의 마지막 부분을 쓰면, PEFT가 그 이름으로 끝나는 선형층을 모든 층에서 찾아 LoRA를 붙인다.

```python
LORA_TARGET_MODULES = ["q_proj", "k_proj", "v_proj", "o_proj", "in_proj_qkv", "in_proj_z", "out_proj", "gate_proj", "up_proj", "down_proj"]
```

| 이름 | 하는 일 |
|---|---|
| `q_proj` (query) | 현재 토큰이 "무엇을 찾는가"를 나타내는 벡터를 만든다 |
| `k_proj` (key) | 각 토큰이 "무엇을 갖고 있는가"를 나타내는 벡터를 만든다 |
| `v_proj` (value) | 선택된 토큰이 실제로 건네줄 내용을 만든다 |
| `o_proj` (output) | 모은 내용을 토큰 벡터에 더할 형태로 바꾼다 |
| `in_proj_qkv`, `in_proj_z`, `out_proj` | 선형 어텐션 층의 선형층. 이름만 다르고, 위의 q, k, v, o처럼 다른 토큰에서 정보를 가져오는 데 쓰인다 |
| `gate_proj`, `up_proj`, `down_proj` | MLP의 선형층. attention이 가져온 정보로 토큰의 벡터를 가공한다 |
{: .table-auto}

256개 expert에는 `target_modules`로 LoRA가 붙지 않는다. 따로 붙이는 옵션(`target_parameters`)도 있지만, 본 학습에서는 메모리 초과 위험이 있어 쓰지 않았다.

<br>

### `get_peft_model`
`LoraConfig`는 설정을 담은 객체일 뿐이고, 모델을 실제로 바꾸는 것은 `get_peft_model`이다. 이 함수는 세 가지 일을 한다.

1. 모델의 모든 파라미터를 고정한다(`requires_grad=False`).
2. `target_modules`에 이름이 맞는 선형층을, 원래 가중치 `W`와 새 가중치 `lora_A`, `lora_B`를 함께 가진 층으로 바꿔 끼운다.
3. 새로 생긴 `lora_A`, `lora_B`만 `requires_grad=True`로 둔다.

그 뒤의 `params = [p for p in model.parameters() if p.requires_grad]`는 LoRA 파라미터만 골라낸다. 이 리스트를 optimizer에 넘기면 LoRA만 학습된다.

<br>

## 메모리를 줄이는 방법 정리
지금까지 나온 메모리 절약 방법을 정리하면 다음과 같다.

| 방법 | 줄이는 것 |
|---|---|
| `logits_to_keep` | logits (13.5GB → 수십 MB) |
| gradient checkpointing | 층마다 저장하는 활성값 |
| LoRA | 기울기와 Adam 상태 (420GB → 19M 파라미터 분량) |
{: .table-auto}

<br>

## optimizer와 학습률 스케줄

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

optimizer는 기울기로 파라미터를 고치는 규칙이다. 가장 단순한 규칙인 SGD는 `w ← w − lr × 기울기`다. 여기서 `lr`(learning rate, 학습률)은 한 번에 움직이는 보폭이다.

AdamW는 파라미터마다 최근 기울기의 평균(방향)과 제곱 평균(크기)을 기억해서, 기울기의 크기와 상관없이 비슷한 보폭으로 움직인다. 갱신 식은 `w ← w − lr × (기울기의 평균) / √(기울기 제곱의 평균)`이다. 이름 끝의 W는 weight decay(매 step 가중치를 조금씩 줄여 과적합을 막는 장치)를 뜻하는데, 여기서는 `weight_decay=0.0`으로 꺼 두었으므로 사실상 Adam이다.

<br>

### step 수

```python
total_steps = min(len(examples) // args.accum, args.max_steps or 10**9)
```

`args.accum`은 8이다. 예시 8개마다 LoRA 파라미터를 한 번 고친다는 뜻이다. 그래서 `total_steps = 2950 // 8 = 368`이고, 1 epoch가 368 step이다. 8개씩 묶고 남는 예시 6개는 쓰지 않는다.

<br>

### warmup과 선형 감소

```python
sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: s / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))
```

학습률은 처음부터 끝까지 같은 값을 쓰지 않는다.

- warmup: 시작 직후에는 Adam이 기억하는 "최근 기울기 평균"이 아직 엉성해서 큰 보폭이 위험하다. 그래서 처음 몇 step은 lr을 0에서 서서히 올린다.
- 선형 감소: 그 뒤로는 lr을 직선으로 줄여 마지막에 0이 되게 한다. 끝으로 갈수록 미세하게 조정하게 된다.

`LambdaLR`은 step 번호 `s`를 받아 "기본 lr에 곱할 배수"를 돌려주는 함수로 스케줄을 만든다.

<br>

## 학습 루프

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
        # (로그 기록과 어댑터 저장)
model.save_pretrained(args.out)
```

<br>

### 예시 하나씩 forward

```python
for i, idx in enumerate(order[: total_steps * args.accum]):
    ids, p_len = examples[idx]
    n_pad = (-len(ids)) % config.PAD_MULTIPLE
    tokens += len(ids)
    ids = torch.tensor(ids + [tok.pad_token_id] * n_pad, device=device)[None]
```

루프 안에서 쓰는 값은 세 가지다.

- `ids`: 예시 하나를 토큰 id로 바꾼 정수 리스트. 프롬프트와 정답, eos가 한 줄로 이어져 있다.
- `p_len`: 프롬프트 부분의 토큰 수. 어디부터가 정답인지 구분하는 데 쓴다.
- `n_pad`: 길이를 128의 배수로 맞추려고 뒤에 붙이는 pad 토큰의 개수(`config.PAD_MULTIPLE = 128`)

`(-len(ids)) % 128`은 다음 128의 배수까지 모자란 개수를 구하는 식이다. 길이가 8,308이면 12가 나와서 pad 12개를 붙여 8,320이 되고, 이미 128의 배수면 0이 나온다. 이렇게 하는 이유는 길이의 가짓수를 줄여 학습 속도를 올리기 위해서다. 최적화 커널이 처음 보는 입력 길이마다 다시 컴파일되기 때문에, 길이가 128의 배수로만 나오게 해서 컴파일 횟수를 줄인다.

`torch.tensor(...)[None]`의 `[None]`은 맨 앞에 차원을 하나 추가해 `[L]`을 `[1, L]`로 만든다. 모델은 `[배치, 길이]` 모양을 받는데, 여기서는 배치가 항상 1이다.

예시 여러 개를 배치로 묶어 한 번에 forward하지 않은 이유는 메모리 때문이다. 예시 하나가 8k~14k 토큰이라서 하나만으로도 GPU가 거의 찬다.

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
        # (로그 기록과 어댑터 저장)
```

여러 예시의 기울기를 평균 내면 예시별 특이값은 상쇄되고 공통된 방향이 남는다. 보통은 예시를 배치로 묶어 이 평균을 구한다. 하지만 메모리 문제 때문에 배치를 쓸 수 없으므로, 예시를 하나씩 넣으면서 기울기를 쌓아 두는 방식을 사용한다. PyTorch의 `backward()`는 기울기를 덮어쓰지 않고 더하기 때문에, 예시를 하나씩 넣고도 배치의 기울기 평균을 구할 수 있다.

![예시 8개의 기울기를 쌓은 뒤 opt.step()으로 한 번 갱신하고 opt.zero_grad()로 비운다](/assets/images/posts/261130-6.png)

예시 8개를 처리한 뒤에 호출하는 세 줄은 각각 다음 일을 한다.

- `opt.step()`: 쌓인 기울기로 LoRA 파라미터를 고친다.
- `sched.step()`: 학습률 스케줄을 한 칸 넘긴다.
- `opt.zero_grad(set_to_none=True)`: 기울기를 비운다. 비우지 않으면 다음 8개의 기울기가 이전 것 위에 계속 더해진다. `set_to_none=True`는 0으로 채우는 대신 아예 없애서 메모리를 조금 아낀다.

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
        # (로그 기록과 어댑터 저장)
```

`clip_grad_norm_(params, 1.0)`은 모든 LoRA 파라미터의 기울기를 하나의 긴 벡터로 보고, 그 길이가 1.0을 넘으면 방향은 그대로 두고 길이만 1.0으로 줄인다. 어쩌다 나오는 거대한 기울기 한 방이 학습을 망치는 것을 막기 위함이다.

<br>

### 로그와 저장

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

step마다 로그를 한 줄씩 남긴다.

| 값 | 설명 |
|---|---|
| `loss` | 최근 8개 예시의 평균 |
| `lr` | 현재 학습률. 스케줄이 의도대로 움직이는지 확인한다 |
| `tokens_per_s` | 처리 속도 |
| `max_mem_gb` | GPU 메모리 최대 사용량 |
{: .table-auto}

`model.save_pretrained()`는 PEFT 모델에서는 어댑터만 저장한다. `A`, `B` 값이 든 `adapter_model.safetensors`와 설정이 든 `adapter_config.json`이 만들어지고, 원래 가중치 72GB는 저장하지 않는다.

<br>

## 정리
지금까지 학습 스크립트 `train_lora.py`를 처음부터 끝까지 살펴봤다. 스크립트가 하는 일을 순서대로 다시 정리하면 다음과 같다.

1. **`encode()`**: 예시를 chat template에 넣어 토큰 id로 바꾸고, 정답이 시작되는 위치를 찾는다.
2. **`answer_loss()`**: 정답 위치에서만 cross-entropy를 구한다.
3. **모델 준비**: 가중치를 읽고 gradient checkpointing을 켠 뒤 LoRA를 붙인다. 원래 가중치는 고정되고 `A`, `B`만 학습된다.
4. **학습 루프**: 예시를 하나씩 forward해 기울기를 8개씩 쌓고, 크기를 1.0으로 제한한 뒤 LoRA 파라미터를 고친다. 학습률은 warmup 뒤 선형으로 줄어든다.
5. **로그와 저장**: step마다 로그를 남기고, 일정 간격으로 어댑터를 저장한다.

한 문장으로 줄이면 "예시를 토큰으로 바꾸고, 정답 위치의 cross-entropy를 구하고, 8개씩 모아 LoRA 파라미터를 고치는" 루프다. 다음 장에서는 이 스크립트를 실제 GPU에서 돌리면서 겪은 문제를 다룬다.

<br>

# 학습 및 트러블슈팅

## RunPod 설정
GPU는 RunPod에서 시간 단위로 빌렸다. pod 하나에서 스모크 테스트, 학습, 평가를 이어서 하고, 끝나면 삭제했다.

<br>

### pod 설정

| 설정 | 값 | 특이사항 |
|---|---|---|
| GPU | RTX PRO 6000 (96GB) × 1 | bf16 가중치 72GB |
| 과금 | On-Demand | |
| 템플릿 | PyTorch 이미지 중 CUDA 12.8 이상 | |
| Container Disk | 150GB | 모델 가중치가 72GB |
| Volume Disk | 30GB | 데이터, 스크립트, 어댑터, 평가 결과를 두는 작업 폴더(`/workspace`) |
| Network Volume | x | 가중치는 매번 새로 받는다 |
| 포트 | 22 (SSH) | |
{: .table-auto}

<br>

### pod 확인

```bash
nvidia-smi
python -c "import torch; print(torch.__version__, torch.version.cuda, torch.cuda.is_available(), torch.cuda.get_device_capability())"
df -h / /workspace
```

`torch.cuda.is_available()`이 `False`면 템플릿에 깔린 PyTorch의 CUDA 버전이 GPU와 맞지 않는 것이다. 이 경우에는 고치기보다 다른 템플릿으로 pod를 다시 만드는 편이 빠르다.

<br>

## 학습이 너무 느린 문제
처음 학습을 돌렸을 때 속도는 370토큰/초였다. 학습 데이터가 2,470만 토큰이므로 1 epoch에 18.5시간이 걸리는 속도다.

<br>

### 원인 1. 최적화 커널이 조용히 꺼져 있었다
GPU에서 실행되는 함수 하나를 커널이라고 한다. 같은 계산이라도 커널을 어떻게 짰느냐에 따라 속도가 몇 배씩 차이 난다.

Qwen3.6의 40층 중 30층(Gated DeltaNet)의 핵심 연산에는 두 가지 구현이 있다.

- 순수 PyTorch 구현, 느리지만 어디서든 돈다.
- `flash-linear-attention`(fla) 패키지가 제공하는 빠른 GPU 전용 구현

transformers는 최적화 커널을 불러오지 못하면 에러 없이 순수 PyTorch 구현으로 돌고, 경고만 한 줄 찍는다. 학습 로그에 바로 그 경고가 있었다.

```
`chunk_gated_delta_rule` is falling back to its reference PyTorch implementation
```

원인은 버전 불일치였다. `pip install`이 받은 fla 최신 버전(0.6.0)이 템플릿에 깔린 torch 2.8.0과 맞지 않았다.

fla를 0.3.2로 내린 이후에, 속도가 370 → 797토큰/초로 개선됨을 확인했다.

<br>

### 원인 2. MoE expert 계산이 CPU 병목이었다
예시 하나(8,128토큰)를 처리하는 시간을 두 가지 방법으로 쟀다.

- `time.time()`: 시작부터 끝까지 실제로 흐른 시간(wall-clock time)을 잰다.
- `torch.profiler`: PyTorch 내장 프로파일러. 연산별로 CPU 시간과 GPU 시간을 따로 기록한다.

```python
def step():
    loss = train_lora.answer_loss(model, t, p_len, y_id, 1.0)
    loss.backward()
    model.zero_grad(set_to_none=True)

# 1) 워밍업 2번: 첫 실행의 컴파일 시간이 섞이지 않게 버린다
for i in range(2):
    step()

# 2) 한 step의 실제 경과 시간: time.time()으로 잰다
torch.cuda.synchronize(); t0 = time.time()
step()
torch.cuda.synchronize(); dt = time.time() - t0        # → 10.2초

# 3) CPU 시간과 GPU 시간: 프로파일러로 잰다
from torch.profiler import profile, ProfilerActivity
with profile(activities=[ProfilerActivity.CPU, ProfilerActivity.CUDA]) as prof:
    step(); torch.cuda.synchronize()
print(prof.key_averages().table(sort_by="self_cpu_time_total", row_limit=18))    # CPU 시간이 큰 연산부터
```

`torch.cuda.synchronize()`는 GPU가 받은 일을 다 끝낼 때까지 기다린다. 프로파일러는 `with` 블록 안에서 실행된 연산을 전부 기록한다. `table()`은 연산마다 CPU 시간, GPU 시간, 호출 횟수를 한 줄씩 찍고, 맨 아래에 모든 연산의 시간을 더한 합계(`Self CPU time total`, `Self CUDA time total`)를 붙인다.

결과는 다음과 같았다.

| | 시간 |
|---|---|
| `step()` 한 번의 실제 경과 시간 (`time.time()`으로 잰 값) | 10.2초 |
| 그중 GPU가 실제로 계산한 시간 (`Self CUDA time total`) | 3.3초 |
{: .table-auto}

10.2초 중 GPU가 일한 시간은 3.3초였고, 나머지 시간에 GPU는 idle임을 알 수 있다. 즉, GPU가 느린 것이 아니라 CPU가 GPU에 일을 주는 속도가 느린 것이다.

PyTorch에서 `a @ b` 같은 연산을 하나 쓰면, 파이썬(CPU)이 그 연산을 준비해서 GPU에 "이 커널을 실행하라"고 던진다. 커널 하나가 큰 일을 하면 준비 비용은 무시할 만하다. 하지만 아주 작은 커널을 수만 번 던지면, 커널을 준비해서 던지는 CPU 쪽 비용이 전체 시간을 지배하고 GPU는 idle 상태로 다음 일을 기다리게 된다.

작은 일을 수만 번 던지는 곳이 바로 MoE expert 계산이다. 프로파일러 표를 CPU 시간순으로 보면 상위 항목이 전부 expert 계산에 쓰이는 작은 연산이다.

transformers의 기본 expert 구현(`eager`)은 expert 256개를 파이썬 `for` 루프로 하나씩 돈다. expert마다 자기에게 배정된 토큰을 골라내고, 그 토큰들만 작은 행렬곱으로 계산한다. 루프를 한 번 돌 때마다 GPU에 작은 일을 몇 개씩 던지는 구조이다.

이 루프가 층마다 256번 돌고, 40층이면 forward 한 번에 256 × 40 = 10,240번을 돌게 된다. backward와 gradient checkpointing의 재계산까지 합치면 약 3배가 된다. 루프 한 번에 작은 일을 몇 개씩 던지므로, 예시 하나에 작은 일을 10만 번 가까이 던지는 셈이다. 게다가 파이썬 루프는 CPU 코어를 하나만 쓰므로 코어가 많아도 빨라지지 않는다.

expert 구현을 `grouped_mm`으로 바꿈으로써 성능 문제를 해결하였다. 토큰을 expert별로 묶어 256개의 행렬곱을 연산 한 번으로 처리하는 방식이다. 앞에서 `from_pretrained`에 넘기던 `experts_implementation="grouped_mm"`이 이 설정이다.

| | eager | grouped_mm |
|---|---|---|
| 예시 하나 (8,128토큰) | 10.2초 | 2.5초 |
| GPU 시간 | 3.3초 | 2.4초 |
| 속도 | 797토큰/초 | 3,255토큰/초 |
{: .table-auto}

GPU 시간이 전체 시간과 거의 같아졌다. GPU가 쉬지 않고 일한다는 뜻이다.

<br>

## 본 학습

```bash
nohup python train_lora.py --data /workspace/sft --out /workspace/adapter > /workspace/train.log 2>&1 &
tail -f /workspace/train.log
```

| 항목 | 값 |
|---|---|
| 예시 / step | 2,950개 / 368 step (1 epoch) |
| 시간 | 147분 |
| 처리량 | 2,470만 토큰, 평균 약 2,800토큰/초 |
| 최대 메모리 | 77.1GB |
| 어댑터 크기 | 76MB |
{: .table-auto}

| step | 1-50 | 51-100 | 101-150 | 151-200 | 201-250 | 251-300 | 301-368 |
|---|---|---|---|---|---|---|---|
| 평균 loss | 0.0153 | 0.0075 | 0.0050 | 0.0048 | 0.0038 | 0.0044 | 0.0047 |
{: .table-auto}

loss는 150 step쯤부터 0.004~0.005에서 평평해졌다. 다만 loss는 대부분 형식 토큰이 차지하므로, 이 숫자만으로는 필터가 좋아졌는지 알 수 없다.

<br>

# 서빙 방법 및 결과
## 어댑터로 추론하기
학습 결과물은 76MB짜리 어댑터 폴더다. 추론할 때는 원래 모델을 먼저 읽고 그 위에 어댑터를 붙인다.

```python
model = AutoModelForCausalLM.from_pretrained(args.model, dtype=torch.bfloat16, device_map=device, experts_implementation=config.EXPERTS_IMPLEMENTATION)
if args.adapter:
    from peft import PeftModel

    model = PeftModel.from_pretrained(model, str(args.adapter))
model.eval()
```

입력은 학습 때의 `prompt`와 똑같이 만든다. system과 user 메시지에 `add_generation_prompt=True`, `enable_thinking=False`를 주고, greedy로 생성한다.

```python
prompt = tok.apply_chat_template(r["messages"][:2], tokenize=True, add_generation_prompt=True, enable_thinking=False, return_dict=False)
ids = torch.tensor(prompt, device=device)[None]
with torch.no_grad():
    out = model.generate(ids, max_new_tokens=config.MAX_NEW_TOKENS, do_sample=False, output_logits=True, return_dict_in_generate=True,
                         pad_token_id=tok.pad_token_id)
```

`output_logits=True`를 주면 생성한 토큰마다 그 자리의 logits를 같이 돌려준다. 이것으로 문서별 점수를 알 수 있다.

<br>

## 결과
지표는 문서 id F1이다. 문항마다 "후보 안의 정답 번호"와 "필터가 고른 번호"로 precision, recall, F1을 구했다.

| | F1 | precision | recall | 전부 일치 | 고른 문서 수 |
|---|---|---|---|---|---|
| LoRA | 0.938 | 0.937 | 0.945 | 0.904 | 1.21 |
| 서비스 필터 (GEPA 프롬프트) | 0.893 | 0.883 | 0.926 | 0.801 | 1.28 |
{: .table-auto}

학습 전과 후의 차이는 실제 출력 하나로도 잘 보인다. 아래는 정답이 1번과 6번인 multi-hop 문항의 문서별 점수다.

| 문서 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |
|---|---|---|---|---|---|---|---|---|---|---|
| 정답 | Y | N | N | N | N | Y | N | N | N | N |
| 학습 전 | 0.96 | 0.92 | 0.00 | 0.97 | 0.00 | 1.00 | 0.00 | 1.00 | 0.93 | 0.00 |
| 학습 후 | 1.00 | 0.01 | 0.00 | 0.01 | 0.00 | 0.98 | 0.00 | 0.00 | 0.00 | 0.00 |
{: .table-auto}

학습 전 모델은 주제가 비슷한 문서 6개에 전부 0.9 이상을 준다. 반면, 학습 후에는 정답 둘만 정확하게 남는다. 이를 통해 모델이 "주제만 같은 문서에 N이라고 말하는 법"을 배웠음을 알 수 있다.
