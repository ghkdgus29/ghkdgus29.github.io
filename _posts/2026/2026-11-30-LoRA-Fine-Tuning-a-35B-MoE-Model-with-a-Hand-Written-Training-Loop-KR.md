---
layout: post
author: Hyun 
title: 35B MoE 모델 LoRA 파인튜닝 - 학습 루프 직접 구현부터 트러블슈팅까지
date:   2026-11-30 00:00:00 +0900
excerpt: "RAG의 LLM 필터를 LoRA로 파인튜닝하면서 학습 루프를 직접 쓰고, 학습 속도를 370 → 3,200토큰/초로 끌어올린 과정"
categories:
 - Engineering
 - LoRA
 - RAG
lang: kr
lang_ref: /LoRA-Fine-Tuning-a-35B-MoE-Model-with-a-Hand-Written-Training-Loop-EN/
---

# 들어가며
- ERP 매뉴얼로 답하는 RAG 챗봇의 답변 품질을 개선하는 작업을 했음 
- 검색 단계에서 검색된 문서 중 답변에 쓸 것을 골라내는 LLM 필터에서 많은 정답 문서를 놓치는 경향을 파악했음
- 처음에는 프롬프트 튜닝으로 정확도를 높이려 했으나, 성능적인 한계에 부딪혔고, 파인튜닝하기로 결심함 
- 이 글은 LLM 필터 모델인 Qwen3.6-35B-A3B에 LoRA 학습 루프를 직접 짜서 붙임으로써, 필터의 문서 id 기반 F1 수치를 높인 과정을 다룬다. 

<br>

# LLM 필터의 문제  
- ERP 매뉴얼을 답변 근거로 쓰는 RAG 챗봇의 검색 파이프라인은 다음과 같다.
```
질문
 → decompose: 질문을 하위 질문으로 나눈다
 → 쿼리(원질문 + 하위 질문)마다 dense 검색 상위 20개 (BGE-M3)
 → reranker로 재정렬 (bge-reranker-v2-m3) 후 쿼리별 순위를 번갈아 뽑아 상위 10개
 → LLM 필터: 10개 중 답변에 필요한 문서만 남긴다
 → 답변 생성
```

- 단계마다 "정답 문서가 아직 남아 있는 비율(recall)"을 쟀다. 

| 단계 | 남은 문서 수 | recall | precision |
|---|---|---|---|
| dense 상위 20개 합집합 | 34.0 | 0.951 | 0.039 |
| reranker 후 상위 10개 | 10.0 | 0.941 | 0.112 |
| LLM 필터 (프롬프트 튜닝 전) | 1.89 | 0.895 | 0.680 |
| LLM 필터 (GEPA로 프롬프트 튜닝) | 1.33 | 0.873 | 0.840 |

- dense에서 reranker 상위 10개까지는 recall이 0.9를 넘는데, LLM 필터를 거친 뒤 정답 손실이 생긴다. 

<br>

- 필터가 틀리면 답변도 같이 틀린다.
- 필터 결과에 따라 답변의 factual correctness(FC)의 비례 관계를 보임을 실험을 통해 알 수 있다.  

| 필터 결과 | 답변 FC |
|---|---|
| 정답 없이 다른 문서를 고름 | 0.322 |
| 정답을 포함하여 다른 문서를 더 고름 | 0.601 |
| 정답을 정확히 고름 (oracle) | 0.897 |

- 오류의 대부분은 **제목이 비슷하지만 세부 절차가 다른 문서 사이의 선택 실수**
- 비슷한 문서를 대신 고르면 답변이 질문에 답하지 못하고, 겹치는 문서를 더 넣으면 답변이 넓고 얕아진다.

<br>

- precision을 높이기 위해 필터 프롬프트는 이미 DSPy의 GEPA로 최적화한 상태
  - 프롬프트 튜닝은 precision이 올라간 대신 recall을 소폭 잃었다. 

- LLM 필터의 경우, open question의 생성과 다르게, 정답 문서를 정확하게 측정할 수 있는 closed question이고, dataset을 만들기도 쉽고 파인튜닝하기도 쉽겠다고 생각했다. 
- <또 파인튜닝을 결정한 이유 한가지정도만 그럴듯하게 너가 생각해주라>

<br>

# 데이터셋 준비
- 필터 학습에는 질문, 후보 문서 10개, 문서별 정답 여부가 필요
- 학습 데이터는 LLM을 이용하여 생성했다.

## 질문 생성
- **매뉴얼 문서 하나를 LLM에게 주고 "이 문서로 답할 수 있는 사용자 질문"을 만들게 한다.** 
- 그러면 그 문서가 곧 그 질문의 정답 문서 
- 매뉴얼 문서 1,670개 중 **테스트셋 정답 문서 221개를 뺀** 1,449개 
- single-hop 문서 1,449개에서 2문항 씩 추출
- multi-hop 문서 간 임베딩 코사인 유사도 0.55~0.85인 두 문서를 엮은 문서 쌍 1,200개 1문항 씩 추출 시도  
  - 두 문서의 유사도가 높더라도, 의미적으로 문서를 엮는 질문을 생성할 수 없다고 판단하면 질문 만들지 않음 
- 질문 생성 시 페르소나 3종 × 스타일 4종 × 길이 3종을 질문마다 무작위 배정 
- 질문 3,883개 (single 2,898 / multi 985)

- 테스트 셋 생성 시 다음을 신경쓰며 작업하였다.
  - 평가 누출 방지, 테스트 셋 정답 문서는 학습 데이터 셋의 출처 문서로 쓰지 않음 
  - multi-hop 질문 생성, single-hop만 학습하면, 정답이 하나로 치우쳐지는 경향이 있을 것 같아서
  - 오타나 구어체, 키워드 나열만 하는 사용자 질문도 생성하여 테스트셋에 포함시켰다.

<br>

## 문서 후보 만들기
- 생성한 질문마다 **운영중인 에이전트와 똑같은 구조의 retrieval**을 돌려 문서 후보 10개 추출
  - 무작위로 고른 문서 9개를 오답으로 넣으면 문제가 너무 쉬워지기 때문
  - 실제 검색을 돌리면 정답과 비슷한 문서들이 후보에 들어오고, 필터가 서비스에서 마주치는 "비슷한 문서 중 가장 구체적으로 맞는 것 고르기"를 그대로 연습하게 된다.


<br>

## 학습 데이터 형식
- 예시 하나를 파인튜닝에 필요한 chat template 메시지로 만든다.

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

- 출력을 "정답 번호 나열"이 아니라 **문서마다 한 줄 Y/N**으로 정한 이유는 문서별로 판단에 대한 확신을 점수로 주기 위함
- 줄마다 Y/N 자리가 하나씩 있으므로, 그 자리에서 모델이 Y를 생성한 확률을 그 문서의 점수로 쓸 수 있다.
  - 번호를 나열하는 형식에서는 문서별 확률을 깔끔하게 얻기 어렵다.

<br>

## 만들어진 데이터셋의 특징 
- train 정답 문서가 후보 10개 안에 모두 있는 경우만 학습 데이터셋으로 사용 

| split | 문항 (single / multi) | Y / N 라벨 수 | 토큰 중앙값 / 최대 | 합계 |
|---|---|---|---|---|
| train | 2,950 (2,447 / 503) | 3,453 / 26,047 | 8,308 / 13,649 | 24.7M |
| val | 303 (268 / 35) | 338 / 2,692 | 8,478 / 13,302 | 2.6M |
| test | 300 (240 / 60) | 343 / 2,657 | 8,432 / 12,770 | 2.5M |

- **예시 하나가 8천~1만 4천 토큰이다.** 문서 10개의 본문이 통째로 들어가기 때문
- **라벨의 88%가 N이다.** 후보 10개 중 정답은 1~2개뿐이다. 전부 N이라고 답해도 88%를 맞히므로 모델이 "웬만하면 N" 쪽으로 기울 위험이 있다. 
  - 성능이 떨어질 경우에 대비해 Y 토큰의 loss를 몇 배로 세는 옵션(`--y-weight`)을 두었다. 

- 서비스에서도 정답은 후보 10개 중 1~2개이므로 이 비율이 실제 분포다. 그래서 가중치 없이 먼저 학습하고, val의 Y 확률 분포를 본 뒤에 가중치가 필요한지 판단하기로 했다. 
- 결론은 없이도 성능 잘 나왔다

<br>

# 학습 루프 구현
- 학습 스크립트 `train_lora.py` 를 보며, 스크립트 이해에 필요한 배경 지식들을 정리하였다. 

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

## LLM은 다음 토큰 분류기
- LLM은 토큰 열을 받아서 **"다음에 올 토큰"을 어휘 전체 중에서 고른다.**
  - Qwen3.6의 어휘는 248,320개이므로 클래스가 248,320개인 분류 문제다.
- LLM 구조는 아래와 같이 간단하게 표현할 수 있다. 

```
input_ids  [1, L]                  정수 id L개 (1 = 배치 크기, L = 문장의 토큰 수)
   |
   | embedding E [248320, 2048]    id마다 E의 해당 행을 꺼낸다 (곱셈이 아니라 조회)
   ↓
embeds     [1, L, 2048]            토큰마다 숫자 2,048개짜리 벡터 하나
   |
   | layer 1                       어느 층에서든 위치 n의 벡터는 토큰 0..n만 보고 만들어진다
   ↓
hidden 1   [1, L, 2048]            
   |
   | layer 2 ~ N                   앞 층의 hidden을 받아 다음 hidden을 만든다
   ↓
hidden N   [1, L, 2048]            
   |
   | lm_head W [248320, 2048]      어휘 토큰마다 한 행
   ↓
logits     [1, L, 248320]          위치 n의 logits = n+1번 토큰 후보별 점수 (248320 = 어휘 크기)
   |
   | softmax                       점수를 합이 1인 확률로 바꾼다
   ↓
probs      [1, L, 248320]          위치 n의 probs = n+1번 토큰 후보별 확률
```

- 위치 `t-1`의 logits가 토큰 `t`를 예측한다.
- 학습할 때는 토큰을 하나씩 생성하지 않고 **정답 문장을 통째로 넣고 forward를 한 번** 해서, 각 위치의 logits가 그 다음 토큰(정답)을 얼마나 잘 맞혔는지를 모든 위치에서 동시에 잰다. 
  - teacher forcing

- 필터 학습(SFT, supervised fine-tuning)은 여기에 조건이 하나 붙는다. 
- 입력의 앞부분(지시문, 질문, 문서 10개)은 모델이 읽기만 하는 **프롬프트**이고, 뒷부분(`[1] N\n[2] Y ...`)만 모델이 배워야 하는 **답**
  - 따라서 loss는 답 토큰에만 건다. 
  - 실제 데이터는 프롬프트가 약 8,300토큰이고 답이 약 52토큰 
  - 전부에 loss를 걸면 학습의 99%가 "매뉴얼 본문 다음 글자 맞히기"가 된다.

- 정리하면 학습 코드가 할 일은 다음과 같다.

1. 메시지를 토큰으로 바꾸고, 어디서부터가 답인지 경계를 구한다 → `encode()`
2. 답 토큰 위치에서만 loss를 계산한다 → `answer_loss()`
3. 그 loss를 줄이는 방향으로 파라미터를 고친다. 단, 35B 전체가 아니라 LoRA 파라미터만 → `main()`

<br>

## `encode()`
- 메시지를 토큰으로 바꾸고, 프롬프트와 답의 경계를 구분짓는다. 

```python
def encode(tok, messages: list[dict]) -> tuple[list[int], int]:
    kw = dict(tokenize=True, enable_thinking=False, return_dict=False)
    full = tok.apply_chat_template(messages, **kw)
    prompt = tok.apply_chat_template(messages[:2], add_generation_prompt=True, **kw)
    assert full[: len(prompt)] == prompt, "생성 프롬프트가 전체 시퀀스의 앞부분과 다르다"
    end = max(i for i, t in enumerate(full) if t == tok.convert_tokens_to_ids("<|im_end|>"))
    return full[: end + 1], len(prompt)
```

### chat template
- LLM은 system, user, assistant라는 역할을 모른다. 
- 토크나이저에 들어 있는 **chat template**이 메시지 목록을 하나의 긴 텍스트로 펼쳐 준다. 
- Qwen 템플릿은 역할마다 `<|im_start|>역할\n내용<|im_end|>\n` 모양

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

- `<|im_start|>`와 `<|im_end|>`는 하나짜리 특수 토큰 
  - `<|im_end|>`는 생성 종료(eos) 토큰이기도 해서, 모델이 이것을 내면 생성이 멈춘다.
- `enable_thinking=False`는 Qwen3의 thinking(추론) 기능을 끈다는 뜻
  - assistant 차례 앞에 빈 `<think>\n\n</think>\n\n` 블록을 넣는 것과 동일
  - 서비스 필터는 thinking을 끄고 사용하므로 학습 데이터도 같은 모양으로 만든다.

`return_dict=False`는 토큰 id 리스트를 그대로 받겠다는 뜻이다. transformers 5에서는 `tokenize=True`가 기본으로 dict 모양의 객체를 돌려준다. 이 옵션을 빼먹으면 `len()`이 토큰 수가 아니라 dict의 키 개수인 2를 돌려준다. 실제로 데이터 통계를 낼 때 모든 예시의 토큰 길이가 2로 나와서 알게 됐다.

### 토큰화를 두 번 하는 이유
loss를 답에만 걸려면 토큰 열의 어디서부터가 답인지 알아야 한다. 그래서 토큰화를 두 번 한다.

- `full`: system + user + assistant(답)까지 전부
- `prompt`: system + user까지만 넣고 `add_generation_prompt=True`

`add_generation_prompt=True`는 끝에 `<|im_start|>assistant\n<think>\n\n</think>\n\n`를 붙인다. "여기서부터 답을 써라"라는 뜻이고, 서비스에서 모델을 부를 때 넣는 입력이 정확히 이 `prompt`다.

토큰을 단순화해서 그리면 이렇다.

```
prompt: [system][질문과 문서][assistant 시작]
full:   [system][질문과 문서][assistant 시작][답 토큰들][<|im_end|>][\n]
        └────── 앞부분이 prompt와 같다 ──────┘
```

`full`의 앞부분이 `prompt`와 똑같으므로 경계는 숫자 하나로 정해진다. `P = len(prompt)`이고, `full[:P]`가 프롬프트, `full[P:]`가 답이다. 함수가 토큰 리스트와 함께 `len(prompt)`를 돌려주는 이유다.

### `assert`가 막는 것
앞부분이 같다는 것은 자동으로 보장되는 규칙이 아니다. 템플릿 작성자가 "assistant 메시지 앞에 붙이는 머리말"과 "`add_generation_prompt=True`일 때 끝에 붙이는 머리말"을 글자 단위로 같게 짜 놓았을 때만 성립한다. 예를 들어 한쪽에만 빈 `<think>` 블록이 들어가는 템플릿이면 이렇게 어긋난다.

```
prompt: [system][질문과 문서][assistant 시작][<think>][</think>]
full:   [system][질문과 문서][assistant 시작][답1][답2]...
                                              ↑ 여기서 어긋남
```

이 상태로 `P`에서 자르면 답의 첫 토큰 두 개가 프롬프트 쪽에 들어가 loss에서 빠진다. 문제는 **에러가 나지 않는다**는 것이다. 숫자 하나로 리스트를 자를 뿐이라 학습은 끝까지 돌고 loss도 내려가고, 결과 모델만 이상해진다. 그때 가서 원인이 이 한 줄이라는 것을 찾기는 어렵다. `assert`는 리스트 비교 한 번의 비용으로 이 조용한 오염을 막는다.

### 마지막 줄바꿈 버리기
템플릿은 `<|im_end|>` 뒤에 `\n`을 하나 더 붙인다. 모델은 `<|im_end|>`에서 멈추므로 그 뒤는 배울 필요가 없다. 마지막 `<|im_end|>`의 위치 `end`를 찾아 `full[: end + 1]`까지만 쓴다.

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

`n_pad`는 뒤의 트러블슈팅에서 추가한 인자다. 우선 `n_pad = 0`이라고 생각하고 읽는다.

### cross-entropy = -log P(정답)
분류 문제의 loss는 "정답 클래스에 준 확률이 1에 얼마나 가까운가"를 잰다. 순서는 이렇다.

1. 모델이 클래스마다 점수(logits)를 낸다.
2. softmax로 점수를 합이 1인 확률로 바꾼다: `exp(점수) / exp(점수)의 합`
3. 정답 클래스의 확률에 `-log`를 취한다.

클래스 3개짜리로 계산해 보면, logits가 `[3, 1.5, 0]`일 때

```
exp        = [20.09, 4.48, 1.00]     합 25.57
softmax    = [0.7856, 0.1753, 0.0391]

정답이 0번이면  loss = -log 0.7856 = 0.24
정답이 2번이면  loss = -log 0.0391 = 3.24
```

같은 출력인데 정답이 무엇이냐에 따라 loss가 다르다. `-log`를 쓰는 이유는 다음 표에서 보인다.

| P(정답) | -log P | 뜻 |
|---|---|---|
| 1 | 0 | 완벽. 벌점 없음 |
| 0.9 | 0.105 | 거의 맞음 |
| 0.5 | 0.69 | 반반 |
| 0.1 | 2.30 | 많이 틀림 |
| 0.001 | 6.9 | 확신하며 틀림 |

0.9를 0.99로 올려도 loss는 0.1 정도만 줄지만, 0.1이 0.001로 나빠지면 4.6이나 뛴다. 그래서 학습은 "이미 맞는 것을 더 확실하게"보다 "확신하며 틀리는 것을 고치는" 쪽으로 훨씬 세게 움직인다.

`F.cross_entropy(logits, targets)`는 softmax, 정답 칸 고르기, `-log`를 한 번에 한다. `reduction="none"`을 주면 평균을 내지 않고 토큰마다의 값을 벡터로 돌려준다. 뒤에서 가중 평균을 직접 내기 위해서다.

### 한 칸 어긋난 짝
전체 길이를 L, 프롬프트 길이를 P, 답 토큰 수를 A라고 하자(L = P + A). 답 토큰은 `P .. L-1`번이다. 토큰 `t`를 예측하는 것은 위치 `t-1`의 logits이므로 필요한 logits는 위치 `P-1 .. L-2`다.

```
위치        ...  P-1    P     P+1   ...   L-2     L-1
토큰        ...  \n     [     1     ...    N     <|im_end|>
                  │     │     │            │
예측 대상         [     1     ]     ... <|im_end|>
```

- `targets = ids[0, p_len : p_len + n_answer]`: 토큰 `P .. L-1`. 정답.
- `logits = out.logits[0, :n_answer]`: 위치 `P-1 .. L-2`의 점수. 예측.

둘 다 길이가 A로 같고, 같은 자리끼리 짝이 맞는다. 맨 끝 위치 `L-1`의 logits는 "`<|im_end|>` 다음에 올 토큰"을 예측하는 자리라 정답이 없어서 쓰지 않는다.

### `logits_to_keep`: 13GB를 만들지 않기
logits의 크기는 `[1, L, 어휘]`다. 가장 긴 예시로 계산하면

```
13,649 위치 × 248,320 어휘 × 4바이트(fp32) ≈ 13.5GB
```

예시 하나를 forward할 때마다 13.5GB짜리 텐서가 생긴다. 가중치만 72GB를 쓰는 96GB GPU에서 이건 감당할 수 없다. 그런데 loss에 필요한 것은 답 위치 약 52개뿐이다.

`logits_to_keep=n`은 **마지막 n개 위치에서만 lm_head를 계산**하라는 인자다. 모델 본체 40층은 여전히 전체 길이를 처리하지만(답을 맞히려면 프롬프트 전체를 읽어야 하므로), 마지막에 hidden 벡터를 어휘 점수로 바꾸는 단계만 일부 위치에서 한다. `n_answer + 1`을 주면 위치 `P-1 .. L-1`의 logits가 나오고, 그중 앞 `n_answer`개(위치 `P-1 .. L-2`)를 쓴다. 53개 위치면 약 53MB다.

`use_cache=False`는 생성용 KV 캐시를 만들지 말라는 뜻이다. 학습에는 필요 없고 메모리만 쓴다.

`.float()`는 logits를 bf16에서 fp32로 올린다. 모델 가중치는 bf16(2바이트 실수)으로 올리는데, bf16은 정밀도가 낮아 softmax와 log 계산이 흔들린다. 53개 위치뿐이라 fp32로 올려도 부담이 없다.

### Y 가중치: 가중 평균
```python
weight = torch.where(targets == y_id, y_weight, 1.0)
return (ce * weight).sum() / weight.sum()
```

`torch.where(조건, a, b)`는 조건이 참인 칸은 a, 거짓인 칸은 b를 넣는다. 정답이 ` Y` 토큰인 칸만 `y_weight`, 나머지는 1이다. 마지막 줄은 가중 평균이다. 토큰 4개(Y, N, N, Y)의 loss가 `[0.5, 0.1, 0.2, 0.4]`이고 `y_weight = 3`이면

```
ce     = [0.5, 0.1, 0.2, 0.4]
weight = [ 3 ,  1 ,  1 ,  3 ]
loss   = (0.5×3 + 0.1×1 + 0.2×1 + 0.4×3) / (3+1+1+3) = 3.0 / 8 = 0.375
```

보통 평균이면 0.3인데 Y 토큰을 3번씩 센 셈이라 0.375가 된다. Y를 놓치는 것이 더 아파지므로 모델의 P(Y)가 전체적으로 위로 밀린다. `y_weight = 1`이면 보통 평균과 같고, 본 학습은 1로 했다.

### loss가 낮다고 Y/N을 잘 고르는 것은 아니다
답 약 52토큰 중 실제 판단인 ` Y`/` N`은 10개뿐이다. 나머지 42개는 `[`, 숫자, `]`, `\n` 같은 형식 토큰이다. 형식 토큰은 둘째 줄부터는 학습하지 않은 모델도 문맥만 보고 거의 맞힌다. 그래서 loss 평균은 형식을 익히는 것만으로도 빠르게 떨어진다. **loss 숫자만으로는 필터 성능을 알 수 없고**, 학습이 끝난 뒤 val 데이터로 F1을 따로 재야 한다.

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

`y_id`를 `"Y"`가 아니라 `" Y"`(앞에 공백)로 구하는 데는 이유가 있다. 토크나이저의 토큰은 글자가 아니라 **사전에 등록된 조각**이고, 앞 공백도 조각의 일부다. `[1] Y`를 쪼개면 `[`, `1`, `]`, ` Y`가 되고, 공백 붙은 ` Y`와 공백 없는 `Y`는 사전에서 번호가 다른 별개의 토큰이다. `"Y"`로 구하면 답에 한 번도 등장하지 않는 토큰을 가리키게 되어 가중치가 아무 데도 붙지 않는다. 이것도 에러 없이 조용히 틀리는 종류의 실수라, ` Y`가 토큰 하나인지 `assert`로 확인한다.

데이터는 2,950개를 시작할 때 전부 토큰화해 메모리에 둔다. `--limit`은 코드 확인용으로 앞의 몇 개만 쓰는 옵션이다.

<br>

## 모델 읽기와 메모리 설정

```python
model = AutoModelForCausalLM.from_pretrained(args.model, dtype=torch.bfloat16, device_map=device, experts_implementation=config.EXPERTS_IMPLEMENTATION)
model.config.use_cache = False
model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
model.enable_input_require_grads()
```

### 모델 구조
Qwen3.6-35B-A3B는 40층짜리 모델이고, 뒤의 내용을 이해하는 데 필요한 특징이 둘 있다.

- **MoE(Mixture of Experts)**: 층마다 MLP가 하나가 아니라 작은 MLP(expert) 256개로 되어 있고, 토큰마다 그중 8개만 골라 쓴다. 전체 파라미터는 35B지만 토큰 하나를 처리할 때 실제로 쓰이는 것은 약 3B다. 이름의 A3B가 이 뜻이다.
- **Gated DeltaNet**: 40층 중 30층은 일반적인 attention 대신 선형 어텐션 계열의 Gated DeltaNet 층이고, 나머지 10층이 일반 attention이다.

두 특징 모두 뒤에서 속도 문제의 원인으로 다시 등장한다.

### `from_pretrained`의 인자
- `AutoModelForCausalLM`: 이 모델의 저장소는 비전 인코더까지 포함하는데, 이 클래스로 읽으면 텍스트 부분만 올라간다.
- `dtype=torch.bfloat16`: 파라미터 하나를 2바이트로 올린다. 35B × 2바이트 ≈ 72GB. fp32(4바이트)면 140GB라 96GB GPU에 올라가지 않는다.
- `device_map=device`: 전부 한 GPU에 올린다.
- `experts_implementation`: MoE expert를 계산하는 방식. 트러블슈팅에서 설명한다.

### gradient checkpointing
가중치 72GB를 올리면 96GB 중 24GB쯤 남는다. 그 안에 13k 토큰짜리 예시의 학습이 들어가게 만드는 장치가 gradient checkpointing이다. 이것을 이해하려면 먼저 **학습이 왜 forward의 중간 결과를 저장해야 하는지** 알아야 한다.

학습은 forward(입력 → loss)와 backward(loss → 각 파라미터의 기울기) 두 단계다. backward는 층을 거꾸로 내려오는데, 어떤 층의 가중치 기울기를 구하려면 **forward 때 그 층에 들어왔던 값**이 필요하다. 숫자 하나짜리 2층 모델로 계산해 본다. 입력 `x = 2`, 가중치 `w1 = 3`, `w2 = 0.5`, 정답은 1이다.

Forward

| 단계 | 계산 | 결과 |
|---|---|---|
| 1층 | `h = w1 × x = 3 × 2` | h = 6 |
| 2층 | `y = w2 × h = 0.5 × 6` | y = 3 |
| loss | `(y − 1)² = 2²` | 4 |

Backward

| 단계 | 계산 | 필요한 forward 값 |
|---|---|---|
| y의 기울기 | `2 × (y − 1) = 4` | y |
| w2의 기울기 | `(y의 기울기) × h = 4 × 6 = 24` | **h = 6** |
| h의 기울기 | `(y의 기울기) × w2 = 4 × 0.5 = 2` | |
| w1의 기울기 | `(h의 기울기) × x = 2 × 2 = 4` | **x = 2** |

`w2`의 기울기를 구하는 순간 `h = 6`이 필요하다. 그래서 보통은 forward를 하면서 각 층의 중간값(활성값, activation)을 전부 메모리에 남겨 두고 backward 때 꺼내 쓴다.

실제 모델에서 이 중간값은 숫자 하나가 아니라 `[토큰 수, hidden 크기]`짜리 텐서이고, 층마다 여러 장씩 생긴다. 크기가 `층 수 × 토큰 수 × hidden 크기`에 비례하므로 토큰이 13,000개면 가중치보다 훨씬 커진다. 맥에서 0.6B 모델과 길이 1,024로 재 봤을 때 가중치가 1.2GB인데 저장된 활성값이 4.56GB였다. 35B 모델에 13k 토큰이면 남은 24GB에 들어갈 수 없다.

**gradient checkpointing은 각 층의 입력만 남기고 층 안쪽의 중간값은 버린다.** backward가 그 층에 도달하면 남겨 둔 입력으로 그 층의 forward를 다시 한 번 계산해 중간값을 복원하고, 쓰고 나서 바로 버린다. 위 예시로 보면 `x = 2`만 남기고 `h = 6`은 버렸다가, backward 때 `x`와 `w1`로 `h`를 다시 계산하는 것이다. 메모리를 시간과 맞바꾸는 장치다. 0.6B 실측에서는 활성값이 4.56GB에서 0.08GB로 줄었고, forward를 한 번씩 더 하는 만큼 시간이 늘었다.

`use_reentrant=False`는 PyTorch의 새 checkpointing 구현을 쓰라는 뜻이다.

### `enable_input_require_grads()`
이 줄은 옛 checkpointing 구현(`use_reentrant=True`)에서 LoRA까지 기울기가 도달하지 않는 문제를 막는 안전장치다.

PyTorch의 autograd는 연산의 입력 중 하나라도 `requires_grad=True`여야 그 연산을 기록하고, 기록된 연산으로만 기울기가 흐른다. LoRA 학습에서는 임베딩을 포함한 원래 가중치가 전부 고정(`requires_grad=False`)이라 첫 층에 들어가는 입력도 False다. 옛 구현은 층 하나를 통째로 상자에 넣어 연산 하나로 등록하는데, 이때 autograd에 보이는 입력이 "층 입력"뿐이다. 층 입력이 False이니 상자가 기록되지 않고, 그 출력도 False가 되어 다음 층도 줄줄이 끊긴다. 상자 안에 있는 LoRA 가중치는 기울기를 받지 못한다.

`enable_input_require_grads()`는 임베딩 **출력** 텐서에 `requires_grad=True`를 붙여서 첫 상자가 기록되게 한다. 임베딩 가중치를 학습하는 것은 아니다. 새 구현에서는 이 문제가 없어서 지금 설정에서는 없어도 기울기가 흐르지만, 비용이 없는 호출이라 누가 설정을 바꿔도 깨지지 않도록 둔다.

<br>

## LoRA 붙이기

```python
lora = LoraConfig(r=config.LORA_R, lora_alpha=config.LORA_ALPHA, lora_dropout=0.0, task_type="CAUSAL_LM",
                  target_modules=config.LORA_TARGET_MODULES, target_parameters=config.LORA_TARGET_PARAMETERS if args.lora_experts else None)
model = get_peft_model(model, lora)
model.print_trainable_parameters()

params = [p for p in model.parameters() if p.requires_grad]
```

### 왜 전체를 학습하지 않나
파라미터 하나를 Adam으로 학습하려면 가중치 외에 기울기 하나와 Adam의 상태 두 개가 더 필요하다. fp32로 파라미터당 12바이트다. 35B × 12바이트 = 420GB. 가중치만 겨우 들어가는 96GB GPU에서는 불가능하다. 데이터가 2,950개뿐이라 350억 개를 전부 움직이면 금방 과적합하기도 한다.

### LoRA의 원리
LoRA(Low-Rank Adaptation)는 선형층 `y = W x`의 `W`를 **고정**하고, 옆에 작은 행렬 두 개를 붙여 보정값을 더한다.

```
y = W x + B (A x) × (alpha / r)
```

`W`가 2048×1024라면 `A`는 r×1024, `B`는 2048×r이다. `r = 16`이면 `A`, `B`의 파라미터 수는 `W`의 2~3%다. 학습하는 것은 `A`와 `B`뿐이다.

- **`B`는 0으로 시작한다.** 그러면 학습 전에는 보정값이 정확히 0이라 원래 모델과 출력이 완전히 같다. 거기서부터 조금씩 벗어난다. `A`는 작은 난수로 시작한다. 둘 다 0이면 기울기도 둘 다 0이 되어 학습이 시작되지 않는다.
- 식을 묶으면 `(W + (alpha/r) × B A) x`다. `W`를 건드리지 않았지만 출력은 가중치를 `W + ΔW`로 고친 모델과 같다. 파인튜닝은 결국 `W`를 `W + ΔW`로 바꾸는 일이고, LoRA는 그 `ΔW`를 `B × A` 꼴로 제한한 것이다.

### 낮은 랭크란
작은 숫자로 보면 `B × A`가 하는 일이 보인다. `r = 1`이고 입력과 출력이 3칸이라고 하자.

```
A = [1 0 2]      B = [1]      x = [3, 5, 1]
                     [2]
                     [3]

1단계  A x = 1×3 + 0×5 + 2×1 = 5           입력 3칸을 숫자 하나로 줄인다
2단계  B × 5 = [5, 10, 15]                  그 숫자를 출력 3칸으로 펼친다
```

`A`는 **입력에서 무엇을 볼지**를 정한다. 여기서는 첫 칸과 셋째 칸을 보고 둘째 칸은 무시한다. `B`는 **출력을 어떻게 바꿀지**를 정한다. 입력을 바꿔 보면

| 입력 x | A x | 보정값 |
|---|---|---|
| `[3, 5, 1]` | 5 | `[5, 10, 15]` |
| `[1, 0, 0]` | 1 | `[1, 2, 3]` |
| `[0, 9, 0]` | 0 | `[0, 0, 0]` |

보정값은 어떤 입력에서도 `[1, 2, 3]`에 숫자 하나를 곱한 꼴이다. 즉 랭크 1 보정은 "입력에서 성질 하나를 재고, 그 값만큼 출력을 한 방향으로 미는" 규칙 하나다. `r = 16`이면 이런 규칙이 16개다.

왜 이 정도로 충분한가에 대한 답은 가설이다. 사전학습된 모델은 이미 언어와 지식을 갖고 있으므로, 새 작업에 맞추는 데 필요한 변화는 소수의 방향을 조정하는 것으로 표현된다는 것이다. LoRA 논문이 이 가설에서 출발했고 작은 r로 전체 파인튜닝에 가까운 결과를 보고했다.

### `LoraConfig`의 값들

| 인자 | 값 | 뜻 |
|---|---|---|
| `r` | 16 | 보정 경로의 폭. 파라미터 수가 r에 비례한다. Y/N 판단은 어려운 작업이 아니라고 보고 고른 보수적인 값 |
| `lora_alpha` | 32 | 보정값에 곱하는 배율은 `alpha / r` = 2. `alpha = 2r`이 관례다 |
| `lora_dropout` | 0.0 | LoRA 경로에 넣는 dropout. 1 epoch만 돌아 과적합 여지가 작아 0 |
| `task_type` | `"CAUSAL_LM"` | 다음 토큰 예측 모델이라는 표시. LoRA 계산은 바꾸지 않고, 모델을 감싸는 클래스와 저장되는 설정만 정한다 |
| `target_modules` | 이름 10개 | LoRA를 붙일 선형층의 이름 |

작은 모델로 r을 4, 16, 64로 바꿔 가며 비교해 봤을 때도 이 작업에서는 큰 r이 이득을 주지 않았다. r 64는 오히려 N 쪽으로 더 세게 기울어 recall이 떨어졌다.

### `target_modules`: 어디에 붙이나
모델 안에는 `y = W x`를 계산하는 선형층(`nn.Linear`)이 수백 개 있고, 각각 이름이 있다. 이름은 폴더 경로처럼 읽는다. 예를 들어 `model.layers.0.self_attn.q_proj`는 0번 층의 attention 안에 있는 `q_proj`다. `target_modules`에 이름의 **마지막 부분**을 쓰면 PEFT가 그 이름으로 끝나는 선형층을 모든 층에서 찾아 LoRA를 붙인다.

```python
LORA_TARGET_MODULES = ["q_proj", "k_proj", "v_proj", "o_proj", "in_proj_qkv", "in_proj_z", "out_proj", "gate_proj", "up_proj", "down_proj"]
```

| 이름 | 어디에 있나 | 하는 일 |
|---|---|---|
| `q_proj`, `k_proj`, `v_proj`, `o_proj` | attention 층 (10층) | 다른 토큰에서 정보를 가져온다. q와 k는 어디를 볼지, v와 o는 무엇을 가져올지 |
| `in_proj_qkv`, `in_proj_z`, `out_proj` | Gated DeltaNet 층 (30층) | 같은 역할의 선형 어텐션 버전 |
| `gate_proj`, `up_proj`, `down_proj` | 모든 층의 공유 expert MLP | 가져온 정보로 토큰의 벡터를 가공한다 |

LoRA 원 논문은 q, v에만 붙였지만 요즘은 선형층 전부에 붙이는 쪽이 일반적이라 그렇게 했다.

붙지 않는 것도 있다. **256개 expert**다. expert들의 가중치는 `nn.Linear` 256개로 나뉘어 있지 않고 `(256, ...)` 모양의 3차원 파라미터 하나에 묶여 있다. `target_modules`는 `nn.Linear`만 찾으므로 여기에는 붙지 않는다. PEFT에는 파라미터를 이름으로 직접 지정하는 `target_parameters`가 있어서 `--lora-experts` 옵션으로 넣어 두었다. 쓸지 말지는 스모크 테스트에서 메모리를 보고 정하기로 했다(결과는 트러블슈팅에서).

### `get_peft_model`이 하는 일
`LoraConfig`는 설정을 담은 객체일 뿐이고, 모델을 실제로 바꾸는 것은 `get_peft_model`이다.

1. 모델의 모든 파라미터를 고정한다(`requires_grad=False`).
2. `target_modules`에 이름이 맞는 선형층을 "원래 `W` + `lora_A` + `lora_B`"를 가진 층으로 바꿔 끼운다.
3. 새로 생긴 `lora_A`, `lora_B`만 `requires_grad=True`다.

그래서 그 다음 줄 `params = [p for p in model.parameters() if p.requires_grad]`가 LoRA 파라미터만 골라낸다. 이 리스트를 optimizer에 넘기면 LoRA만 학습된다. `print_trainable_parameters()`의 실제 출력은 다음과 같았다.

```
trainable params: 19,169,280 || all params: 34,679,779,968 || trainable%: 0.0553
```

346억 개 중 1,917만 개, 0.055%만 학습한다.

메모리를 줄이는 장치가 세 가지 나왔는데, 각각 줄이는 대상이 다르다.

| 장치 | 줄이는 것 |
|---|---|
| `logits_to_keep` | logits (13.5GB → 수십 MB) |
| gradient checkpointing | 층마다 저장하는 활성값 |
| LoRA | 기울기와 Adam 상태 (420GB → 19M 파라미터 분량) |

<br>

## optimizer와 학습률 스케줄

```python
total_steps = min(len(examples) // args.accum, args.max_steps or 10**9)
warmup = max(1, int(total_steps * config.WARMUP_RATIO))
opt = torch.optim.AdamW(params, lr=args.lr, weight_decay=0.0)
sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: s / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))
```

### optimizer
optimizer는 기울기로 파라미터를 고치는 규칙이다. 가장 단순한 규칙(SGD)은 `w ← w − lr × 기울기`다. `lr`(learning rate, 학습률)은 한 번에 움직이는 보폭이다.

**AdamW**는 파라미터마다 최근 기울기의 평균(방향)과 제곱 평균(크기)을 기억해서, 기울기의 크기와 상관없이 비슷한 보폭으로 움직이게 한다. 신경망은 파라미터마다 기울기 크기가 천차만별이라 이 방식이 표준이다. 이름 끝의 W는 weight decay(가중치를 조금씩 0으로 당기는 규제)인데 `weight_decay=0.0`으로 꺼 두었으므로 사실상 Adam이다. `lr`은 1e-4로, LoRA에서 흔히 쓰는 값이다.

### step 수
`total_steps = 2950 // 8 = 368`. 예시 8개(`accum`)마다 파라미터를 한 번 고치므로 1 epoch가 368 step이다. 나누어떨어지지 않는 예시 6개는 쓰지 않는다. `--max-steps`는 스모크 테스트용 제한이다.

### warmup과 선형 감소
학습률은 처음부터 끝까지 같은 값을 쓰지 않는다.

- **warmup**: 시작 직후에는 Adam이 기억하는 "최근 기울기 평균"이 아직 엉성해서 큰 보폭이 위험하다. 처음 몇 step은 lr을 0에서 서서히 올린다. `368 × 0.03`을 내림한 11 step이 warmup이다.
- **선형 감소**: 그 뒤로는 lr을 직선으로 줄여 마지막에 0이 되게 한다. 끝으로 갈수록 미세하게 조정한다.

`LambdaLR`은 step 번호 `s`를 받아 "기본 lr에 곱할 배수"를 돌려주는 함수로 스케줄을 만든다. 코드의 람다가 그것이다.

```
s < 11   →  s / 11                  0 → 1로 올라간다
s ≥ 11   →  (368 − s) / (368 − 11)   1 → 0으로 내려간다
```

실제 학습 로그의 lr도 이 모양이다.

| step | 1 | 2 | 5 | 11 | 12 | 200 | 368 |
|---|---|---|---|---|---|---|---|
| lr (로그) | 9.1e-6 | 1.8e-5 | 4.5e-5 | 1.0e-4 | 9.97e-5 | 4.7e-5 | 0 |

한 가지 짚어 둘 점이 있다. 로그의 lr은 그 step을 밟은 **뒤에** 스케줄을 한 칸 넘긴 값이다. 람다는 `s = 0`에서 0을 돌려주므로 맨 첫 step은 lr 0으로 밟힌다. 즉 첫 8개 예시는 파라미터를 바꾸지 못한다. 368 step 중 하나라 결과에 영향은 없지만, 코드를 그대로 읽으면 나오는 사실이다.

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

### 순서 섞기
`order`는 예시 번호를 섞은 것이다. 데이터 파일에는 같은 섹션에서 나온 질문들이 붙어 있어서, 순서대로 넣으면 비슷한 예시가 몰린다. seed를 고정해 매번 같은 순서로 섞는다.

`model.train()`은 모델을 학습 모드로 바꾼다. dropout처럼 학습 때와 추론 때 다르게 동작하는 부품을 위한 것이다. 여기서는 dropout이 0이라 실질적인 차이는 없지만 관례로 둔다.

### 예시 하나씩 forward
`torch.tensor(...)[None]`의 `[None]`은 맨 앞에 차원을 하나 추가해 `[L]`을 `[1, L]`로 만든다. 모델은 `[배치, 길이]` 모양을 받는데, 여기서는 배치가 항상 1이다.

보통은 예시 여러 개를 배치로 묶어 한 번에 forward한다. 그렇게 하지 않은 이유는 두 가지다.

- **메모리**: 예시 하나가 8k~14k 토큰이라 하나만으로도 GPU가 거의 찬다.
- **패딩 낭비**: 길이가 다른 예시를 묶으려면 짧은 쪽을 긴 쪽에 맞춰 빈 토큰으로 채워야 한다. 8k짜리와 14k짜리를 묶으면 6k 토큰의 계산이 버려진다.

### gradient accumulation
그런데 예시 하나의 기울기는 "그 예시 하나가 원하는 방향"일 뿐이다. 예시마다 방향이 달라서, 하나씩 보고 파라미터를 고치면 매번 다른 예시에 끌려 다닌다. 여러 예시의 기울기를 평균 내면 예시마다의 특이한 부분은 상쇄되고 공통된 방향이 남는다. 배치를 쓰는 이유가 이것이다.

배치를 한 번에 forward할 수 없으니 **시간으로 나눠서 같은 평균을 만든다.** PyTorch의 `backward()`는 기울기를 덮어쓰지 않고 **더한다**. 이 성질을 이용한다.

```
예시 1 forward → (loss₁ / 8).backward()     기울기 = g₁/8
예시 2 forward → (loss₂ / 8).backward()     기울기 = g₁/8 + g₂/8
...
예시 8 forward → (loss₈ / 8).backward()     기울기 = (g₁ + ... + g₈) / 8
opt.step()                                   평균 기울기로 파라미터를 한 번 고친다
opt.zero_grad()                              쌓인 기울기를 비운다
```

`loss / args.accum`으로 미리 나누는 이유는 더한 결과가 합이 아니라 **평균**이 되게 하려는 것이다. 나누지 않으면 기울기가 8배 커져서 lr을 8배 키운 것과 같아진다. 이렇게 하면 기울기 기준으로는 배치 8과 같은 값이 나오고, 메모리에는 예시 하나 분량의 중간값만 올라간다.

`if (i + 1) % args.accum == 0` 안이 8개마다 한 번 실행되는 부분이다.

### gradient clipping
`clip_grad_norm_(params, 1.0)`은 모든 LoRA 파라미터의 기울기를 하나의 긴 벡터로 보고, 그 길이(norm)가 1.0을 넘으면 **방향은 그대로 두고 길이만 1.0으로** 줄인다. 어쩌다 나오는 거대한 기울기 한 방이 학습을 망치는 것을 막는 안전장치다. Adam은 기울기 크기를 어차피 정규화하므로 평소에는 거의 영향이 없고, 이상한 예시에 대한 보험에 가깝다.

### step
- `opt.step()`: 쌓인 기울기로 LoRA 파라미터를 고친다.
- `sched.step()`: 학습률 스케줄을 한 칸 넘긴다.
- `opt.zero_grad(set_to_none=True)`: 기울기를 비운다. 비우지 않으면 다음 8개의 기울기가 이전 것 위에 계속 더해진다. `set_to_none=True`는 0으로 채우는 대신 아예 없애서 메모리를 조금 아낀다.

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

step마다 한 줄씩 남긴다. 각 값을 무엇에 쓰는지가 중요하다.

| 값 | 무엇을 보나 |
|---|---|
| `loss` | 최근 8개 예시의 평균. 오르거나 `nan`이 되면 lr이 큰 것이다 |
| `lr` | 스케줄이 의도대로 움직이는지 |
| `tokens_per_s` | 처리 속도. 전체 토큰 수(24.7M)를 이 값으로 나누면 남은 시간과 비용이 나온다 |
| `max_mem_gb` | GPU 메모리 최대 사용량. 96GB에 얼마나 가까운지 |

`loss`를 최근 8개의 평균으로 찍는 이유는, 마지막 예시 하나의 loss만 찍으면 예시에 따라 값이 크게 튀기 때문이다.

`model.save_pretrained()`는 PEFT 모델에서는 **어댑터만** 저장한다. `A`, `B` 값이 든 `adapter_model.safetensors`와 설정이 든 `adapter_config.json`이 생긴다. 원래 가중치 72GB는 저장하지 않는다. 이번 학습의 어댑터는 76MB였다. 50 step마다 저장해서 중간에 끊겨도 결과가 남게 했다.

여기까지가 학습 코드 전체다. 줄여 말하면 "예시를 토큰으로 바꾸고, 답 위치의 cross-entropy를 구하고, 8개씩 모아 LoRA 파라미터를 고치는" 루프다.

<br>

# 학습 시 트러블슈팅
## 맥에서 먼저 돌려 보기
GPU를 빌리기 전에 같은 스크립트를 맥에서 Qwen3-0.6B로 돌렸다. 예시 4개로 2 step을 학습하고, 어댑터를 저장하고, 평가까지 한 번에 도는지 확인하는 용도다. 맥에서는 초당 9토큰이라 이것만 65분이 걸렸지만, 여기서 잡은 문제들은 GPU 위에서 잡았다면 전부 요금이 됐을 것들이다.

- 앞에서 말한 `return_dict=False` 누락(토큰 길이가 전부 2로 나오는 버그)
- 평가의 최대 생성 길이: 학습 전 모델은 `[1] Y  \n`처럼 줄마다 공백 토큰을 더 써서, 최대 64토큰으로는 10줄이 다 나오기 전에 잘렸다. 128로 올렸다.

<br>

## RunPod 설정
GPU는 RunPod에서 시간 단위로 빌렸다. pod 하나에서 스모크 테스트, 학습, 평가를 이어서 하고 끝나면 삭제하는 방식이다.

### pod 설정

| 설정 | 값 | 이유 |
|---|---|---|
| GPU | RTX PRO 6000 (96GB) × 1 | bf16 가중치 72GB + 학습 메모리가 한 장에 들어가야 한다 |
| 과금 | On-Demand | Spot은 중간에 회수될 수 있다. 몇 시간짜리 학습이 끊기면 안 된다 |
| 템플릿 | RunPod 공식 PyTorch 이미지 중 CUDA 12.8 이상 | RTX PRO 6000은 Blackwell 세대라 CUDA 12.8 미만 이미지에서는 PyTorch가 GPU를 잡지 못한다 |
| Container Disk | 150GB | 모델 가중치가 67GB다. 기본값 20GB로는 받을 수 없다 |
| Volume Disk | 30GB | 데이터, 스크립트, 어댑터, 평가 결과를 두는 작업 폴더(`/workspace`) |
| Network Volume | 안 씀 | 가중치는 매번 새로 받는다. 볼륨 월 요금을 피한다 |
| 포트 | 22 (SSH) | 다른 포트는 필요 없다 |

계획은 더 싼 Community Cloud($1.69/시간)였는데, 당일에는 해당 GPU가 없어서 Secure Cloud($2.49/시간)로 만들었다. 디스크와 포트 같은 값은 Deploy 화면의 템플릿 옆 Set overrides에서 고친다.

### 접속하고 처음 확인할 것

```bash
nvidia-smi
python -c "import torch; print(torch.__version__, torch.version.cuda, torch.cuda.is_available(), torch.cuda.get_device_capability())"
df -h / /workspace
```

`torch.cuda.is_available()`이 `False`면 템플릿의 CUDA 버전이 GPU와 맞지 않는 것이다. 이 경우 고치려 하지 말고 pod를 지우고 다시 만드는 편이 빠르다.

### 설치

```bash
export PIP_BREAK_SYSTEM_PACKAGES=1

# 가중치를 먼저 백그라운드로 받기 시작한다 (67GB)
pip install -U "huggingface_hub[cli]"
nohup hf download Qwen/Qwen3.6-35B-A3B > /workspace/download.log 2>&1 &

# 템플릿에 깔린 torch는 그대로 두고 그 위에 설치한다
pip install -U transformers accelerate peft
pip install "flash-linear-attention==0.3.2"
PATH=/usr/local/cuda/bin:$PATH CUDA_HOME=/usr/local/cuda MAX_JOBS=32 pip install --no-build-isolation causal-conv1d
```

데이터와 스크립트는 맥에서 `scp`로 올렸다. 학습 데이터에는 매뉴얼 본문이 들어 있어서 Hugging Face Hub 같은 외부 저장소에는 올리지 않았고, 작업이 끝나면 pod를 삭제해 데이터까지 지웠다.

### 설정에서 걸렸던 것들

**SSH 공개키는 pod를 만들기 전에 등록해야 한다.** RunPod는 pod가 시작될 때 계정에 등록된 공개키를 넣어 준다. pod를 만든 뒤에 키를 등록하면 직접 접속이 안 된다. 나는 늦게 등록해서, RunPod의 프록시 SSH로 들어가 `~/.ssh/authorized_keys`에 공개키를 직접 한 줄 추가해 해결했다.

**`pip install`이 거부된다(PEP 668).** 요즘 리눅스 배포판은 시스템 Python에 `pip`로 패키지를 까는 것을 막는다. OS 패키지 관리자(apt)가 관리하는 Python 환경을 `pip`가 덮어써서 망가뜨리는 일을 막기 위한 규칙이고, `externally-managed-environment` 에러로 나타난다. 보통은 가상환경을 만들라는 뜻이지만, 이 템플릿은 torch가 시스템 Python에 깔려 있어서 같은 환경에 설치해야 한다. 어차피 쓰고 버릴 컨테이너이므로 `PIP_BREAK_SYSTEM_PACKAGES=1`로 규칙을 풀었다.

**Stop이 아니라 Terminate.** 작업이 끝나면 어댑터, 로그, 평가 결과를 맥으로 가져온 뒤 pod를 Terminate한다. Stop은 볼륨 요금이 계속 나간다.

**과금은 pod가 떠 있는 시간 전체다.** 가중치를 받는 동안에도, 설치하는 동안에도 요금이 나간다. 그래서 가중치 다운로드를 백그라운드로 먼저 걸어 두고 그 사이에 설치한다.

<br>

## 스모크 테스트
본 학습 전에 3 step짜리 학습과 20문항 평가를 먼저 돌렸다. 본 학습은 몇 시간짜리라, 도중에 죽을 수 있는 이유를 몇 분 안에 미리 확인해 두려는 것이다.

| 확인할 것 | 어떻게 |
|---|---|
| bf16 가중치가 GPU 한 장에 올라가는가 | 모델 로드가 끝나는지 |
| LoRA가 어디에 붙는가 | `print_trainable_parameters` 출력 |
| 가장 긴 예시가 메모리에 들어가는가 | 로그의 `max_mem_gb` |
| 속도 | 로그의 `tokens_per_s` → 본 학습 시간과 비용 |
| 학습 전 모델이 출력 형식을 지키는가 | 평가 결과의 생성 텍스트가 10줄인지 |

여기서 `--lora-experts`(256개 expert에도 LoRA를 붙이는 옵션)를 쓸지도 정했다.

| | 기본 LoRA | `--lora-experts` |
|---|---|---|
| 학습 파라미터 | 19.2M (0.055%) | 942M (2.6%) |
| 최대 메모리 | 78.2GB | 94.6GB |
| 어댑터 크기 | 76MB | 3.6GB |

expert에도 붙이면 메모리가 96GB 한계 직전까지 간다. 긴 예시에서 메모리 초과로 죽을 위험이 있고, 파라미터가 50배 늘어나는데 Y/N을 고르는 작업에서 그만한 이득이 있다는 근거가 없다. 쓰지 않기로 했다.

메모리와 형식은 문제가 없었다. 문제는 속도였다.

<br>

## 학습이 너무 느리다: 370토큰/초
첫 스모크 테스트의 속도는 **370토큰/초**였다. 학습 데이터가 2,470만 토큰이므로 1 epoch에 18.5시간, 약 $46이다. 예산은 $10~20이었다.

로그에 보이는 것은 숫자 하나뿐이라 어디가 느린지는 알 수 없다. 세 가지 방법으로 원인을 찾았다.

1. **경고 로그를 읽는다.**
2. **프로파일러로 CPU 시간과 GPU 시간을 따로 잰다.**
3. **통제 실험을 한다.** 한 번에 한 가지만 바꿔서 잰다.

원인은 세 가지가 겹쳐 있었다.

### 원인 1. 최적화 커널이 조용히 꺼져 있었다
먼저 용어부터. GPU에서 실행되는 함수 하나를 **커널**이라고 부른다. 같은 계산이라도 커널을 어떻게 짰느냐에 따라 속도가 몇 배씩 차이 난다.

Qwen3.6의 40층 중 30층인 Gated DeltaNet 층에는 핵심 연산이 하나 있고, transformers에는 이 연산의 구현이 두 가지 들어 있다.

- **참조 구현**: 순수 PyTorch 연산을 조합해 쓴 것. 느리지만 어디서든 돈다.
- **최적화 커널**: `flash-linear-attention`(fla) 패키지가 제공하는 GPU 전용 구현.

transformers는 fla가 import되면 최적화 커널을 쓰고, 안 되면 참조 구현으로 돌면서 경고를 한 줄 찍는다. 학습 로그에 그 경고가 있었다.

```
`chunk_gated_delta_rule` is falling back to its reference PyTorch implementation
```

이상한 점은 `import fla`는 잘 된다는 것이었다. 원인은 버전이었다. `pip install flash-linear-attention`은 최신 버전(0.6.0)을 설치하는데, 이 버전은 triton의 새 기능을 쓴다. 템플릿의 torch 2.8.0에 묶여 있는 triton은 3.4.0이라 그 기능이 없다. 그래서 패키지 최상위(`import fla`)는 불러와지지만 실제 커널을 가져오는 줄에서 ImportError가 난다. transformers는 이 실패를 "fla가 없다"로 처리하고 조용히 느린 길로 간다.

여기서 triton은 GPU 커널을 파이썬 문법으로 작성하게 해 주는 언어이자 컴파일러다. torch가 의존성으로 함께 설치하므로 버전이 torch에 묶여 있다.

같은 층에 쓰이는 `causal-conv1d` 패키지는 다른 이유로 설치되지 않았다. 소스를 직접 빌드해야 하는데 CUDA 컴파일러(nvcc)가 `/usr/local/cuda/bin`에 있고 PATH에는 없어서 빌드가 실패했다.

**해결**: fla를 triton 3.4와 맞는 0.3.2로 내리고, causal-conv1d는 nvcc 경로를 PATH에 넣어 빌드했다(위 설치 명령이 그 결과다). 예시 하나를 반복해서 잰 속도가 370에서 797토큰/초가 됐다.

여기서 얻은 교훈은 **"설치됨"과 "쓰임"은 다르다**는 것이다. import가 되는지가 아니라 실행 로그에 fallback 경고가 없는지를 봐야 한다.

### 원인 2. MoE expert 계산이 CPU 병목이었다
797토큰/초도 여전히 느렸다. 이번에는 `torch.profiler`로 예시 하나(8,128토큰)의 forward와 backward를 쟀다. 뼈대는 이런 식이다.

```python
from torch.profiler import ProfilerActivity, profile

with profile(activities=[ProfilerActivity.CPU, ProfilerActivity.CUDA]) as prof:
    loss = answer_loss(model, ids, p_len, y_id, 1.0)
    loss.backward()
print(prof.key_averages().table(sort_by="self_cpu_time_total", row_limit=15))
```

결과가 원인을 바로 보여 줬다.

| | 시간 |
|---|---|
| 한 step 전체 | 10.2초 |
| GPU가 실제로 계산한 시간 | 3.3초 |
| CPU 시간 | 14.9초 |

10.2초 중 GPU가 일한 시간은 3.3초뿐이다. 나머지 시간에 GPU는 놀고 있었다. (CPU 시간은 프로파일러가 연산별로 합산한 값이라 전체 경과 시간보다 크게 나왔다.) **GPU가 느린 것이 아니라 CPU가 GPU에 일을 주는 속도가 느린 것**이다.

왜 이런 일이 생기는지는 GPU 연산이 실행되는 방식을 보면 이해된다. PyTorch에서 `a @ b` 같은 연산을 하나 쓰면, 파이썬(CPU)이 그 연산을 준비해서 GPU에 "이 커널을 실행하라"고 던진다. 커널 하나가 큰 일을 하면 준비 비용은 무시할 만하다. 그런데 아주 작은 커널을 수만 번 던지면, 커널을 준비해서 던지는 CPU 쪽 비용이 전체 시간을 지배하고 GPU는 다음 일을 기다리게 된다.

프로파일 상위 항목은 작은 행렬곱(`aten::mm`), `aten::nonzero`, `aten::index`, `aten::index_add_`였다. 전부 MoE expert 계산의 부품이다. transformers의 기본 expert 구현(`eager`)은 개념적으로 이렇게 돈다.

```python
# 개념을 보이기 위한 의사 코드
for e in range(256):                              # expert 256개를 파이썬 루프로
    idx = (assigned == e).nonzero()               # 이 expert에 배정된 토큰을 찾고
    out.index_add_(0, idx, x[idx] @ W[e])         # 작은 행렬곱을 해서 제자리에 더한다
```

토큰마다 256개 중 8개의 expert만 쓰므로 expert별로 토큰을 골라내 따로 계산하는 것이다. 이것이 층마다 256번, 40층, forward와 backward, 그리고 gradient checkpointing의 재계산까지 곱해지면 예시 하나에 작은 커널을 수만 개 던지게 된다. 호스트의 CPU 코어가 아무리 많아도 파이썬 루프는 한 코어만 쓴다.

**해결**: transformers에는 expert 구현을 고르는 옵션이 있다. `experts_implementation="grouped_mm"`은 토큰을 expert별로 묶어서 256개의 행렬곱을 연산 한 번으로 처리한다. `from_pretrained`에 넘기던 그 인자다.

| | eager | grouped_mm |
|---|---|---|
| 예시 하나 (8,128토큰) | 10.2초 | 2.5초 |
| CPU 시간 | 14.9초 | 3.1초 |
| GPU 시간 | 3.3초 | 2.4초 |
| 속도 | 797토큰/초 | 3,255토큰/초 |

GPU 시간이 전체 시간과 비슷해졌다. 이제 GPU가 병목이고, 이것이 정상이다. 다른 선택지인 `batched_mm`은 모든 expert를 모든 토큰에 펼쳐 계산하는 방식이라 96GB에서 메모리 초과로 죽었다.

교훈은 **느리면 먼저 CPU 시간과 GPU 시간을 따로 재라**는 것이다. GPU가 전체 시간의 3분의 1만 일하고 있다면 더 좋은 GPU로 바꿔도 소용이 없다.

### 원인 3. 처음 보는 길이마다 커널을 다시 컴파일했다
3,255토큰/초는 **같은 예시를 반복해서** 잰 숫자였다. 실제 학습처럼 서로 다른 예시를 넣으면 다시 느려졌다. 통제 실험을 했다.

| 실험 | 예시당 시간 |
|---|---|
| 같은 예시를 3번 반복 (3번째) | 2.5초 |
| 길이가 다른 예시 12개, 1회차 | 평균 8.7초 |
| 같은 12개, 2회차 | 평균 2.4초 |

처음 보는 길이는 느리고, 한 번 본 길이는 빠르다. 1회차의 12개 중 하나만 2.3초로 빨랐는데, 그 예시는 앞에서 본 예시와 길이가 거의 같았다.

원인은 **JIT 컴파일**이다. fla의 커널은 triton으로 작성되어 있고, triton은 커널을 미리 컴파일해 두지 않고 **실행하는 시점에** 컴파일한다(Just-In-Time). 컴파일 결과는 입력의 모양 등으로 만든 키로 캐시되어, 같은 키가 다시 오면 재사용된다. fla는 시퀀스를 64토큰 단위 청크로 나눠 처리하는데, 이 커널의 캐시 키에 청크 수가 들어간다. 그래서 **처음 보는 청크 수(길이 ÷ 64)마다 컴파일이 다시 일어난다.** 새 길이 하나에 약 17초였다.

학습 예시 2,950개는 길이가 3k~13.6k 사이에 제각각이라 거의 전부가 "처음 보는 길이"다. 컴파일에만 2,950 × 17초, 약 14시간이 든다. 처음의 370토큰/초는 원인 1, 2에 이것까지 섞인 숫자였다.

**해결**: 입력 길이를 **128의 배수로 맞춘다.** 모자란 만큼 뒤에 pad 토큰을 붙인다. 길이가 128의 배수만 나오게 되면 서로 다른 길이가 80개 안팎으로 줄어든다. 컴파일은 80 × 17초로 약 25분이고, 낭비되는 토큰은 예시당 평균 64개(0.8%)다.

코드 변경은 작다. 학습 루프의 이 줄이다.

```python
n_pad = (-len(ids)) % config.PAD_MULTIPLE      # PAD_MULTIPLE = 128
ids = torch.tensor(ids + [tok.pad_token_id] * n_pad, device=device)[None]
```

`(-len) % 128`은 "다음 128의 배수까지 모자란 수"를 구하는 식이다. 길이가 8,308이면 `8,308 = 64 × 128 + 116`이므로 12가 나오고, pad 12개를 붙여 8,320(= 65 × 128)이 된다. 이미 128의 배수면 0이다.

`answer_loss`도 pad를 loss에서 빼도록 바꿨다. 이 예시(P = 8,256, 답 52개, pad 12개)로 따라가 보면

```
ids 길이                  8,320  (원래 8,308 + pad 12)
n_answer                  8,320 − 12 − 8,256 = 52
logits_to_keep            52 + 1 + 12 = 65        → 위치 8,255 .. 8,319의 logits
out.logits[0, :52]        위치 8,255 .. 8,306      → 답 토큰을 예측하는 자리만
targets = ids[8256:8308]  토큰 8,256 .. 8,307      → 답 토큰 52개
```

마지막 65개 위치의 logits를 계산한 뒤 앞의 52개만 쓴다. pad 위치의 logits는 계산은 되지만 loss에 들어가지 않는다.

### pad가 결과를 바꾸지 않는가
뒤에 토큰을 붙였는데 앞쪽 계산이 달라지면 안 된다. 원리적으로는 달라지지 않는다. 이 모델은 causal(인과적) 모델이라 각 위치는 **자기보다 앞에 있는 토큰만** 본다. 뒤에 붙인 pad는 앞 위치의 출력에 영향을 줄 수 없다.

그런데 실제로 35B 모델에서 "프롬프트만", "프롬프트 + 답", "프롬프트 + 답 + pad"를 각각 넣고 같은 위치의 logits를 비교하니 최대 1~2, 평균 0.2의 차이가 났다. 뒤의 토큰이 앞으로 새는 버그인지, 수치 잡음인지 가려야 했다.

1. 4층짜리 작은 무작위 모델을 같은 구조로, **fp32**로 만들어 같은 비교를 했다. 차이는 4e-7이었다. 구현 경로(참조 구현, fla 커널, eager, grouped_mm 모두)는 인과적이다.
2. 35B에서 답 토큰을 무작위로 바꿔도, 커널을 참조 구현으로 바꿔도 같은 크기의 차이가 났다. 반면 같은 입력을 두 번 돌리면 차이가 0이었다.

결론은 **bf16의 반올림 잡음**이다. 입력 길이나 expert별 토큰 수가 달라지면 행렬곱이 내부적으로 쪼개지는 방식과 더하는 순서가 달라진다. 수학적으로는 같은 계산이지만 bf16은 정밀도가 낮아 더하는 순서에 따라 끝자리가 달라지고, 그 차이가 40층을 지나며 쌓인다. loss로 보면 0.0067과 0.0023 정도의 차이라 학습에는 영향이 없다.

여기서 얻은 것은 **수치가 바뀌었다고 바로 버그는 아니다**라는 점이다. 버그인지 잡음인지는 "fp32 소형 모델"이나 "같은 입력 재실행"처럼 통제된 비교로 가른다.

### 속도 개선 요약

| 단계 | 속도 (토큰/초) | 한 것 |
|---|---|---|
| 처음 | 370 | |
| 1. 커널 설치 바로잡기 | 797 | fla 0.6.0 → 0.3.2, causal-conv1d 빌드 |
| 2. MoE 계산 방식 변경 | 3,255 (같은 길이 반복) | `experts_implementation="grouped_mm"` |
| 3. 길이를 128 배수로 패딩 | 약 3,200 (실제 학습 조건) | 커널 컴파일 횟수 감소 |

진단에 GPU 시간 약 1.5시간(약 $4)을 썼고, 본 학습 예상 비용이 $46에서 $6이 됐다.

<br>

## 평가에서는 커널을 끈다
평가는 학습과 반대였다. 평가에서는 `generate`로 답을 생성하므로 입력 뒤에 pad를 붙일 수 없다. 모델이 pad 다음에 이어 쓰게 되기 때문이다. 그래서 문항마다 프롬프트 길이가 다르고, fla 커널은 문항마다 컴파일을 한다.

| | 문항당 시간 |
|---|---|
| fla 커널 (매번 컴파일) | 13.6초 |
| 참조 구현 | 5초 |

평가에서는 느리다던 참조 구현이 오히려 빠르다. 같은 어댑터와 같은 10문항으로 비교했을 때 생성 텍스트는 10개 모두 같았고 F1도 같았다. 그래서 평가 스크립트는 모델을 불러오기 전에 fla를 막는다.

```python
sys.modules["fla"] = None
```

`sys.modules`에 `None`을 넣어 두면 그 이름의 import가 ImportError로 실패한다. 원인 1에서 본 "fla가 없으면 참조 구현으로 간다"는 동작을 이번에는 일부러 이용한 것이다.

<br>

## 학습 완료를 `pgrep`으로 판단하지 말 것
사소하지만 돈이 나간 실수도 하나 적는다. 학습이 끝나면 평가를 자동으로 이어서 돌리려고, 맥에서 SSH로 "`pgrep -f train_lora.py`가 아무것도 못 찾을 때까지 기다렸다가 평가 시작"이라는 명령을 걸어 두었다.

학습은 07:42에 끝났는데 평가는 08:25에야 시작했다. `pgrep -f`는 프로세스의 **명령줄 전체**에서 문자열을 찾는다. 그런데 감시하려고 건 SSH 명령의 명령줄에도 `train_lora.py`라는 문자열이 들어 있었다. 감시 명령이 자기 자신을 학습 프로세스로 착각하고, 시간 제한에 걸릴 때까지 43분을 기다린 것이다. 그동안 GPU는 놀았다.

완료 여부는 프로세스 이름이 아니라 **결과물**로 판단하는 편이 안전하다. 로그의 마지막 줄(`저장: ...`)이나 완료 표시 파일을 기다리면 된다.

<br>

## 본 학습
```bash
nohup python train_lora.py --data /workspace/sft --out /workspace/adapter > /workspace/train.log 2>&1 &
tail -f /workspace/train.log
```

SSH 연결이 끊겨도 학습이 이어지도록 `nohup`으로 띄웠다. 결과는 다음과 같다.

| 항목 | 값 |
|---|---|
| 예시 / step | 2,950개 / 368 step (1 epoch) |
| 시간 | 147분 |
| 처리량 | 2,470만 토큰, 평균 약 2,800토큰/초 |
| 최대 메모리 | 77.1GB |
| 어댑터 크기 | 76MB |

로그의 `tokens_per_s`는 시작부터의 누적 평균이라, 초반에는 길이별 커널 컴파일이 섞여 낮게 나오고 뒤로 갈수록 올라간다. 실제 로그에서 1 step 때 558, 50 step 때 1,836, 200 step 때 2,568, 마지막에 2,796이었다.

| step | 1-50 | 51-100 | 101-150 | 151-200 | 201-250 | 251-300 | 301-368 |
|---|---|---|---|---|---|---|---|
| 평균 loss | 0.0153 | 0.0075 | 0.0050 | 0.0048 | 0.0038 | 0.0044 | 0.0047 |

loss는 150 step쯤부터 0.004~0.005에서 평평해졌다. 다만 앞에서 말했듯 loss는 대부분 형식 토큰이 차지하므로, 이 숫자만으로는 필터가 좋아졌는지 알 수 없다.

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

입력은 학습 때의 `prompt`와 똑같이 만든다. system과 user 메시지에 `add_generation_prompt=True`, `enable_thinking=False`를 준 것이다. 그리고 greedy(매번 확률이 가장 높은 토큰을 고르는 방식)로 생성한다.

```python
prompt = tok.apply_chat_template(r["messages"][:2], tokenize=True, add_generation_prompt=True, enable_thinking=False, return_dict=False)
ids = torch.tensor(prompt, device=device)[None]
with torch.no_grad():
    out = model.generate(ids, max_new_tokens=config.MAX_NEW_TOKENS, do_sample=False, output_logits=True, return_dict_in_generate=True,
                         pad_token_id=tok.pad_token_id)
```

`output_logits=True`를 주면 생성한 토큰마다 그 자리의 logits를 같이 돌려준다. 이것으로 문서별 점수를 만든다.

## 문서별 점수: Y의 확률

```python
def doc_scores(tok, gen_ids, step_logits, y_ids, n_ids, n_docs):
    """생성 토큰 중 Y/N 토큰 자리마다 P(Y)/(P(Y)+P(N)). 줄 수나 번호가 안 맞으면 None."""
    probs = []
    for t, logits in zip(gen_ids, step_logits):
        if t in y_ids | n_ids:
            p = torch.softmax(logits[0].float(), dim=-1)
            py, pn = sum(p[i].item() for i in y_ids), sum(p[i].item() for i in n_ids)
            probs.append(py / (py + pn) if py + pn > 0 else 0.0)
    numbers = [int(m) for m in re.findall(r"\[(\d+)\]\s*[YN]", tok.decode(gen_ids, skip_special_tokens=True))]
    return probs if numbers == list(range(1, n_docs + 1)) and len(probs) == n_docs else None
```

모델이 `[3] N`을 생성했다고 하자. ` N`이 나온 자리의 logits에 softmax를 하면 어휘 전체에 대한 확률이 나온다. 그중 Y에 준 확률과 N에 준 확률만 꺼내 `P(Y) / (P(Y) + P(N))`을 계산한다. 이것이 3번 문서의 점수다. 모델이 N이라고 썼더라도 Y에 0.4를 줬다면 점수는 0.4 근처가 되어, "N이긴 한데 확신은 없다"는 정보가 남는다.

- 학습 때와 달리 여기서는 공백이 붙은 ` Y`와 공백이 없는 `Y`를 **둘 다** Y로 센다. 모델이 어쩌다 공백 없는 쪽을 내도 틀린 답이 아니기 때문이다.
- 출력이 10줄이 아니거나 번호가 1~10 순서가 아니면 점수 없음(`None`)으로 처리한다. 평가 603문항 × 2(학습 전, 후) 전체에서 형식이 깨진 경우는 한 번도 없었다.

## 임계값 고르기
점수가 임계값 이상인 문서를 고른다. 하나도 없으면 점수가 가장 높은 문서 하나를 고른다(필터가 아무것도 안 남기면 답변을 만들 수 없으므로).

임계값은 **val에서 정하고 test에는 그 값을 그대로 쓴다.** val 303문항에서 0.05 간격으로 임계값을 훑어 F1이 가장 높은 값을 골랐고, 0.45가 나왔다. test에서 임계값을 고르면 test 점수가 실제보다 좋게 나오므로 그렇게 하지 않는다.

## 결과
지표는 문서 id F1이다. 문항마다 "후보 안의 정답 번호"와 "필터가 고른 번호"로 precision, recall, F1을 구해 평균한다. 정답이 후보에 있는 292문항이 대상이다. 세 가지를 같은 후보에서 비교했다.

| | 임계값 | F1 | precision | recall | 전부 일치 | 고른 문서 수 |
|---|---|---|---|---|---|---|
| **LoRA** | 0.45 | **0.938** | 0.937 | 0.945 | 0.904 | 1.21 |
| 서비스 필터 (GEPA 프롬프트) | - | 0.893 | 0.883 | 0.926 | 0.801 | 1.28 |
| 학습 전 모델 (같은 Y/N 프롬프트) | 0.95 | 0.790 | 0.771 | 0.897 | 0.586 | 1.64 |

- **LoRA와 GEPA의 차이**: F1 +0.045, precision +0.054. 짝지은 bootstrap(292문항을 복원 추출로 5,000번 다시 뽑아 차이의 분포를 본다)의 95% 구간이 F1 [+0.018, +0.073], precision [+0.024, +0.082]로 둘 다 0을 포함하지 않는다. recall 차이 +0.019는 구간 [-0.009, +0.046]이 0을 포함해서 올랐다고 말할 수 없다.
- **어디서 이득이 났나**: single-hop에서 F1 0.910 → 0.964, multi-hop에서 0.828 → 0.839다. 이득은 주로 "비슷한 문서들 중에서 정답 하나를 정확히 하나만 고르는 것"에서 났다. 처음에 분석했던 필터의 주된 오류 유형이 줄어든 것이다.
- **학습 전 모델과의 차이**: 같은 프롬프트, 같은 채점 방식에서 0.790 → 0.938이다. F1이 1이 아닌 문항이 121개에서 28개로 줄었다.

학습 전과 후가 어떻게 다른지는 실제 출력 하나로 잘 보인다. 정답이 1번과 6번인 multi-hop 문항의 문서별 점수다.

| 문서 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |
|---|---|---|---|---|---|---|---|---|---|---|
| 정답 | Y | N | N | N | N | Y | N | N | N | N |
| 학습 전 | 0.96 | 0.92 | 0.00 | 0.97 | 0.00 | 1.00 | 0.00 | 1.00 | 0.93 | 0.00 |
| 학습 후 | 1.00 | 0.01 | 0.00 | 0.01 | 0.00 | 0.98 | 0.00 | 0.00 | 0.00 | 0.00 |

학습 전 모델은 주제가 비슷한 문서 6개에 전부 0.9 이상을 준다. 그래서 임계값을 훑은 범위의 끝인 0.95까지 올려도 문서를 평균 1.64개 고른다. 학습 후에는 정답 둘만 남는다. 학습이 가르친 것은 주로 **"주제만 같은 문서에 N이라고 말하는 법"**이다.

라벨 불균형 걱정도 여기서 풀렸다. LoRA 모델은 임계값에 둔감했다. test F1이 임계값 0.10부터 0.75까지 전부 0.938~0.945 사이였다. 점수가 0 근처와 1 근처로 뚜렷하게 갈린다는 뜻이고, 모델이 N 쪽으로 기울어 정답을 놓치는 현상은 없었다. 그래서 `--y-weight`는 쓰지 않았다.

## 비용

| 항목 | 비용 |
|---|---|
| 합성 질문 생성 (LLM API) | $5.75 |
| 후보 생성의 decompose (LLM API) | 약 $6.6 |
| reranker 후보 채점 (맥, 12시간) | $0 |
| GPU: 스모크 테스트와 속도 진단 | 약 $5 |
| GPU: 본 학습 | 약 $6 |
| GPU: 평가 4회 (val/test × 학습 전/후) | 약 $3.4 |
| GPU: 평가 대기 실수 | 약 $1.8 |

GPU는 pod 전체로 약 6시간, $15 정도를 썼다.

## 서비스에 올리기
평가는 Hugging Face `generate`로 한 건씩 돌렸다. 603문항을 한 번 재는 데는 충분하지만 서비스용은 아니다. 서비스에는 vLLM으로 올릴 계획이고, **이 부분은 아직 측정하지 않았다.** 방법만 적어 둔다.

LoRA 어댑터를 서빙하는 방법은 두 가지다.

**1. 원래 모델 + 어댑터를 같이 올린다.** vLLM은 서버를 띄울 때 어댑터를 이름과 함께 등록할 수 있다.

```bash
vllm serve Qwen/Qwen3.6-35B-A3B --max-model-len 16384 \
  --enable-lora --lora-modules filter=/path/adapter --max-lora-rank 16
```

요청의 `model` 값에 원래 모델 이름을 쓰면 어댑터 없이, 어댑터 이름(`filter`)을 쓰면 어댑터를 붙여서 돈다. 지금 파이프라인은 질문 분해와 답변 생성에도 같은 35B 모델을 쓰므로, 서버 한 대가 원래 모델(분해, 생성)과 필터 모델(어댑터)을 동시에 서빙할 수 있다. 어댑터가 76MB뿐이라 모델을 두 벌 올릴 필요가 없다. LoRA가 원래 가중치를 건드리지 않고 옆에 붙는 구조이기 때문에 가능한 일이다.

**2. 어댑터를 가중치에 합친다(merge).** LoRA의 식은 `(W + (alpha/r) × B A) x`로 묶을 수 있었다. `B A`를 `W`에 실제로 더해 버리면 어댑터 없는 보통 모델 하나가 된다. PEFT의 `merge_and_unload()`가 이 일을 한다. 추론 때 보정 경로를 따로 계산하지 않아도 되지만, 원래 모델도 같이 써야 하는 경우에는 70GB짜리 모델이 두 벌 필요해진다. 1번이 안 될 때의 예비안이다.

서비스에 올리기 전에 확인해야 할 것은 두 가지다.

- **양자화 뒤의 성능**: 서비스에서는 메모리를 줄이려고 가중치를 fp8로 양자화해서 올릴 가능성이 높다. 어댑터는 bf16 가중치 위에서 학습했으므로, 양자화된 가중치 위에서도 F1 0.938이 유지되는지 같은 test 300문항으로 다시 재야 한다.
- **Y/N 글자를 그대로 써도 되는가**: 서빙에서는 확률을 꺼내지 않고 모델이 쓴 Y/N 글자를 그대로 파싱하는 편이 단순하다. 글자를 그대로 쓰는 것은 사실상 임계값 0.5를 쓰는 것과 같은데, 위에서 본 대로 0.10~0.75 구간의 F1이 거의 같으므로 문제가 없을 것으로 본다.

지연 시간도 줄어들 것으로 기대한다. 기존 GEPA 필터는 추론(reasoning)을 거친 뒤 번호를 나열하지만, 학습한 필터는 thinking 없이 약 52토큰만 출력한다. 입력 쪽도 짧아졌다. 지시문 부분이 GEPA가 만든 지시문과 DSPy 필드 형식을 합쳐 764토큰이었는데, 학습한 필터는 고정 지시문 139토큰이면 된다. 하는 일이 프롬프트가 아니라 가중치에 들어갔기 때문이다. 실제 지연 시간은 vLLM에 올린 뒤에 측정해서 덧붙일 예정이다.

<br>

# 마치며
정리하면 이번 작업에서 얻은 것은 다음과 같다.

- **어디를 고칠지는 측정이 정한다.** 단계별 recall을 재 보니 정답 손실의 대부분이 필터에서 났고, 그래서 임베딩이 아니라 필터를 학습했다.
- **학습 데이터는 서비스와 같은 경로로 만든다.** 후보를 실제 검색으로 뽑아야 필터가 서비스에서 마주칠 "비슷한 문서들"을 연습한다. 평가셋의 정답 문서는 학습에서 빼고, 검증셋은 문서 단위로 분리한다.
- **학습 루프는 생각보다 짧다.** 토큰화, 답 위치의 cross-entropy, 기울기 누적, optimizer step이 전부다. 나머지 줄은 대부분 메모리를 아끼는 장치(`logits_to_keep`, gradient checkpointing, LoRA)다.
- **조용히 틀리는 곳에 `assert`를 둔다.** 프롬프트와 답의 경계, ` Y` 토큰 id처럼 틀려도 에러 없이 학습이 끝나는 곳들이다.
- **속도 문제는 측정으로 푼다.** fallback 경고, CPU 시간과 GPU 시간의 분리, 한 번에 하나만 바꾸는 통제 실험. 이 세 가지로 370토큰/초가 3,200토큰/초가 됐다.
- **loss는 성능이 아니다.** loss는 형식 토큰만 익혀도 떨어진다. 성능은 따로 떼어 둔 데이터의 F1로 잰다.

직접 루프를 쓰기로 한 결정은 비용이 꽤 들었다. 사전 공부에 며칠을 썼고, 프레임워크였다면 알아서 처리해 줬을지 모를 문제들을 직접 만났다. 대신 속도가 370토큰/초로 나왔을 때 어디를 열어 봐야 하는지 알 수 있었고, `n_pad` 같은 수정을 loss 함수에 직접 넣을 수 있었다. 결과가 예상과 다를 때 손댈 수 있는 코드라는 점이 가장 큰 수확이었다.

<br>

# 출처
- [LoRA: Low-Rank Adaptation of Large Language Models](https://arxiv.org/abs/2106.09685)
- [QLoRA: Efficient Finetuning of Quantized LLMs](https://arxiv.org/abs/2305.14314)
- [Gated Delta Networks: Improving Mamba2 with Delta Rule](https://arxiv.org/abs/2412.06464)
- [Hugging Face PEFT 문서](https://huggingface.co/docs/peft)
- [flash-linear-attention](https://github.com/fla-org/flash-linear-attention)
- [PEP 668 – Marking Python base environments as "externally managed"](https://peps.python.org/pep-0668/)
- [vLLM LoRA Adapters 문서](https://docs.vllm.ai/en/latest/features/lora.html)
