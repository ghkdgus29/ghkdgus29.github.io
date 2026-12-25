---
layout: post
author: Hyun 
title: MCP 서버의 사용자 승인 구현과 코드 개선
date:   2026-12-25 17:04:00 +0900
excerpt: "도구 실행 도중 사용자 승인을 받는 기능을 구현하고, 더 읽기 쉬운 코드로 개선한 과정"
categories:
 - Engineering
 - Python
 - MCP
lang: kr
lang_ref: /Implementing-User-Approval-in-an-MCP-Server-EN/
---

# 들어가며
이 글에서는 직접 만든 MCP 서버 `talos`를 예시로 사용한다. `talos`는 Claude Code가 사내 ERP 웹사이트 업무 화면을 조작할 수 있게 도구를 제공하는 파이썬 프로그램이다.

먼저 MCP 서버에 디버거를 붙이는 방법을 정리한다. 그다음 도구 실행 도중에 사용자 승인을 받는 기능을 어떻게 구현했고, 그 코드를 어떻게 더 읽기 쉽게 고쳤는지 다룬다.

<br>

# MCP 서버 디버깅
## 방법
먼저 프로젝트 폴더에서 아래 명령어로 MCP 서버를 등록한다.

```bash
claude mcp add --scope local talos -- uv run --project /path/to/talos --with debugpy python -m debugpy --listen 5678 -m talos mcp
```

다음으로 VSCode가 이 서버에 붙을 수 있도록 `launch.json`에 설정을 추가한다.

```json
{
    "version": "0.2.0",
    "configurations": [
        {
            // ...
        },
        {
            "name": "talos mcp에 붙기 (5678)",
            "type": "debugpy",
            "request": "attach",
            "connect": { "host": "127.0.0.1", "port": 5678 },
            "justMyCode": true
        }
    ]
}
```

이제 Claude Code 세션을 열고, VSCode의 Run and Debug에서 방금 추가한 설정을 실행하면 된다. MCP 서버 소스에 브레이크포인트를 걸고 디버깅할 수 있다.

<br>

## 명령어 분석
등록 명령은 앞에서부터 해석된다. 각 프로그램은 자기 몫만 읽고 나머지를 다음 프로그램에 넘긴다.

![등록 명령을 claude, uv, python, debugpy, talos가 차례로 자기 몫만 읽고 나머지를 다음으로 넘기는 순서](/assets/images/posts/261225.png)

`--scope local talos`는 이 MCP 서버를 이 프로젝트에서 나만 쓰도록 등록한다는 뜻이다. user scope로 등록하면 다른 프로젝트에서도 디버그 서버가 뜨기 때문에 local로 제한했다.

`--project /path/to/talos`는 해당 경로의 `pyproject.toml`을 찾아 그 프로젝트의 `.venv`를 사용하게 하고, `--with debugpy`는 이번 실행에만 `debugpy` 패키지를 추가한다.

<br>

## 디버깅 구조
Claude Code는 stdin/stdout으로 MCP 메시지를 주고받고, VSCode는 5678 포트의 debugpy adapter를 거쳐 디버거 메시지를 주고받는다.

![Claude Code는 stdin/stdout으로, VSCode는 5678 포트의 debugpy adapter를 거쳐 같은 서버 프로세스에 연결되는 구조](/assets/images/posts/261225-2.png)

<br>

# 도구를 멈춰 두고 사용자 승인을 기다리기
조회 도구는 단순하다. 요청을 받고, 실행하고, 결과를 응답하면 끝이다. 반면 저장 도구는 사용자의 승인이 필요하다. 실행 도중에 멈춰서 "저장할까요?"를 물어야 한다.

그런데 최신 MCP 스펙에서는 서버가 클라이언트에 먼저 요청을 보낼 수 없다. 그럼 실행 중이던 도구는 어떻게 멈춰 있다가 이어서 실행될 수 있을까?

<br>

## 클라이언트와 서버
![Claude Code(MCP 클라이언트), talos mcp(MCP 서버), ERP 화면이 차례로 연결되고, Claude Code와 talos mcp는 stdin/stdout으로 통신하는 구조](/assets/images/posts/261225-3.png)

MCP 서버가 처리하는 요청은 크게 두 가지다. `tools/list`는 도구의 이름, 설명, parameter 형식을 알려주는 요청으로, 구현은 반환하지 않는다. `tools/call`은 이름으로 도구를 찾아 실행하고 결과를 돌려주는 요청이다.

반대로 MCP 서버가 클라이언트를 통해 사용자에게 묻는 기능은 elicitation이라고 한다. 이 글에서 다루는 승인이 여기에 해당한다.

<br>

## 승인을 묻는 두 가지 방식
MCP 구버전에서는 요청을 처리하는 도중에 서버가 거꾸로 물어본다.

![이전 규격: talos가 tools/call을 처리하는 도중에 Claude Code로 저장할까요?라는 요청을 보내고, 수락을 받은 뒤 저장 완료를 응답하는 순서](/assets/images/posts/261225-4.png)

Python SDK에서는 `elicit_form()`을 호출하고 답을 기다리면 된다.

```python
async def on_call_tool(ctx, params):
    reply = await ctx.session.elicit_form(  # 여기서 답이 올 때까지 기다린다
        message="저장할까요?",
        requested_schema={"type": "object", "properties": {}},
        related_request_id=ctx.request_id,
    )
    text = "저장 완료" if reply.action == "accept" else "저장하지 않음"
    return types.CallToolResult(content=[types.TextContent(type="text", text=text)])
```

`requested_schema`는 승인 창에 띄울 입력칸이다. 비워 두면 수락/거절만 묻는다. 

이 코드를 신버전으로 연결하면 아래 오류가 난다. 서버가 먼저 요청을 보낼 통로가 없기 때문이다.

```
MCPError: Cannot send 'elicitation/create': this transport context has no back-channel for server-initiated requests.
```

<br>

MCP 신버전(2026-07-28 이후)에서는 질문을 응답으로 돌려주고, 클라이언트가 답을 들고 다시 오기를 기다린다.

![2026-07-28 규격: 첫 요청은 질문과 번호표 abc를 응답받고 끝나며, 도구는 멈춘 채 남아 있다가 수락과 번호표를 담은 두 번째 요청이 오면 저장을 마치는 순서](/assets/images/posts/261225-5.png)

같은 질문을 이번에는 `InputRequiredResult`에 담아 **반환**한다.

```python
return types.InputRequiredResult(
    input_requests={"approval": types.ElicitRequest(params=types.ElicitRequestFormParams(...))},
    request_state="abc",  # 번호표
)
```

클라이언트는 같은 `tools/call`을 다시 보내면서 답은 `input_responses["approval"]`에, 번호표는 `request_state`에 담는다. 번호표는 두 번째 요청이 어느 도구에 대한 답인지 찾는 데 쓴다.

**실행 중이던 도구를 어떻게 할지**는 서버가 직접 정해야 한다. 이 챕터에서 처럼, 도구를 멈춰 두었다가 이어서 실행한다면, 요청은 두 번이지만 **도구 실행은 한 번** 발생한다.

<br>

## 미니 MCP 서버 예제 코드
이 구조를 설명하기 위해 `talos`에서 필요한 부분만 남긴 미니 MCP 서버를 만들었다. MCP Python SDK(`mcp` 2.3.0)를 사용하고, 신버전 연결만 다룬다.

```python
import asyncio
import sys

import mcp.types as types
from mcp.server.lowlevel import Server
from mcp.server.stdio import stdio_server


def log(message):
    print(message, file=sys.stderr)  # stdout은 MCP 메시지가 오가는 길이라 쓰면 안 된다


def text_result(text):
    return types.CallToolResult(content=[types.TextContent(type="text", text=text)])


def input_required(question, state):
    form = types.ElicitRequestFormParams(
        message=question,
        requested_schema={"type": "object", "properties": {}},  # 입력칸 없이 수락/거절만 묻는다
    )
    return types.InputRequiredResult(
        input_requests={"approval": types.ElicitRequest(params=form)},
        request_state=state,  # 번호표
    )


async def on_list_tools(ctx, params):
    tool = types.Tool(name="save", description="작성한 글을 저장한다", input_schema={"type": "object"})
    return types.ListToolsResult(tools=[tool])


def serve(on_call_tool):
    server = Server("demo", on_list_tools=on_list_tools, on_call_tool=on_call_tool)

    async def main():
        async with stdio_server() as (read, write):
            await server.run(read, write, server.create_initialization_options())

    asyncio.run(main())
```
> `mcp_base.py`

<br>

```python
import asyncio
import uuid
from contextvars import ContextVar
from dataclasses import dataclass, field

from mcp_base import input_required, log, serve, text_result


@dataclass
class Call:
    task: asyncio.Task | None = None  # 도구 실행
    asked: asyncio.Event = field(default_factory=asyncio.Event)  # "질문이 생겼다"
    question: str = ""
    answer: asyncio.Future | None = None  # 사용자의 답(ElicitResult)이 들어올 자리


current: ContextVar[Call] = ContextVar("current")  # 지금 도구를 실행시킨 호출
parked: dict[str, Call] = {}  # 번호표 -> 승인을 기다리는 호출


async def approve(question):
    call = current.get()
    call.question = question
    call.answer = asyncio.get_running_loop().create_future()
    call.asked.set()
    log("[도구] 승인 대기")
    reply = await call.answer  # (A) 도구가 멈추는 곳
    return reply is not None and reply.action == "accept"


async def save_tool():
    log("[도구] 화면 조작")
    await asyncio.sleep(0.1)
    if not await approve("저장할까요?"):
        return "저장하지 않음"
    log("[도구] 재개, 저장")
    return "저장 완료"


async def on_call_tool(ctx, params):
    call = parked.pop(params.request_state, None)
    if call is None:  # 처음 온 요청
        log("[요청 1] tools/call")
        call = Call()
        current.set(call)
        call.task = asyncio.create_task(save_tool())
    else:  # 답을 들고 다시 온 요청
        log("[요청 2] tools/call + 답 + 번호표")
        reply = (params.input_responses or {}).get("approval")
        call.answer.set_result(reply)
    return await until_done_or_asked(call)


async def until_done_or_asked(call):
    asked = asyncio.create_task(call.asked.wait())
    # (B) 도구가 끝나거나, 질문이 생기거나
    await asyncio.wait({call.task, asked}, return_when=asyncio.FIRST_COMPLETED)
    asked.cancel()
    if call.task.done():
        return text_result(call.task.result())
    call.asked.clear()
    state = uuid.uuid4().hex
    parked[state] = call
    return input_required(call.question, state)


serve(on_call_tool)
```
> `server.py`: 도구를 멈춰 두고 승인을 기다리는 부분

<br>

```python
import asyncio
import sys

import mcp.types as types
from mcp import Client, StdioServerParameters


async def on_elicit(ctx, params):  # Claude Code라면 여기서 승인 창을 띄운다
    print("[클라이언트] 승인 창:", params.message, "-> 수락")
    return types.ElicitResult(action="accept")


async def main():
    server = StdioServerParameters(command=sys.executable, args=["server.py"])
    async with Client(server, elicitation_callback=on_elicit) as client:
        result = await client.call_tool("save")  # 호출은 한 번만 쓴다
        print("[클라이언트] 결과:", result.content[0].text)


asyncio.run(main())
```
> `client.py`: Claude Code를 대신하는 MCP 클라이언트

<br>

세 파일을 같은 폴더에 두고 클라이언트를 실행하면 다음과 같이 출력된다.

```bash
uv run --with mcp==2.3.0 python client.py
```

```
[요청 1] tools/call
[도구] 화면 조작
[도구] 승인 대기
[클라이언트] 승인 창: 저장할까요? -> 수락
[요청 2] tools/call + 답 + 번호표
[도구] 재개, 저장
[클라이언트] 결과: 저장 완료
```

`call_tool()`은 한 번만 호출했는데 서버에는 요청이 두 번 왔다. 핵심은 **도구를 요청과 다른 Task로 띄우는 것**이다. 그래서 요청이 끝나도 도구는 남는다.

<br>

### 이벤트 루프로 따라가기
Task와 Future가 깨어나는 원리는 [미니 이벤트 루프 글](/Building-Your-Own-Event-Loop-KR/)에서 다뤘다. `asyncio.wait`, `asyncio.sleep`과 MCP SDK가 내부에서 만드는 Task와 Future는 생략했다.

코드의 (A)는 도구가 사용자의 답을 기다리는 곳이고, (B)는 요청이 도구를 기다리는 곳이다. 아래 그림은 각 STEP이 끝난 순간의 모습이다. READY에 있는 Task는 곧 실행되고, 대기 중인 Task는 다른 쪽에서 깨워 줘야 실행된다.

<br>

**STEP 1. 요청 1이 도구를 띄우고 (B)에서 멈춘다**

> `요청 1 Task`
> - `on_call_tool()` 실행
> - `create_task(save_tool())`로 도구 Task를 READY에 넣음
> - `until_done_or_asked()`의 (B) `await asyncio.wait(...)`에서 제어권을 넘김

![STEP 1: 요청 1 Task가 도구 Task를 만들고 멈춤. 이벤트 루프의 READY 큐에는 도구 Task가 있고, 요청 1 Task는 (B)에서 대기 중](/assets/images/posts/261225-6.png)

<br>

**STEP 2. 도구가 승인이 필요해져 (A)에서 멈춘다**

> `도구 Task`
> - `save_tool()` 실행
> - `approve()`가 답이 들어올 빈 Future를 `call.answer`에 만들고, `call.asked.set()`으로 요청 1 Task를 깨움
> - (A) `await call.answer`에서 제어권을 넘김

![STEP 2: 도구 Task가 승인을 물어보고 멈춤. READY 큐에는 요청 1 Task가 있고, 도구 Task는 (A)에서 완료되지 않은 Future를 대기 중](/assets/images/posts/261225-7.png)

<br>

**STEP 3. 요청 1이 질문을 응답하고 끝난다**

> `요청 1 Task`
> - (B) 바로 다음 줄인 `asked.cancel()`부터 재개
> - `parked[state] = call`로 멈춘 도구를 번호표와 함께 보관
> - `return input_required(...)`로 질문을 응답

![STEP 3: 요청 1 Task가 질문을 응답하고 종료. READY 큐는 비었고, 도구 Task는 (A)에서 계속 대기 중이며 parked의 Call이 도구 Task를 가리킴](/assets/images/posts/261225-8.png)

요청 1 Task는 사라졌지만 도구 Task와 지역 변수, 열어 둔 화면은 그대로다.

<br>

**STEP 4. 요청 2가 번호표로 Call을 찾아 답을 넣는다**

> `요청 2 Task`
> - `on_call_tool()`의 첫 줄 `parked.pop(...)`에서 멈춰 둔 `Call`을 꺼냄
> - `call.answer.set_result(reply)`로 답을 넣어 도구 Task를 깨움
> - 요청 1과 마찬가지로 (B)에서 제어권을 넘김

![STEP 4: 요청 2 Task가 Future에 답을 넣고 멈춤. READY 큐에는 도구 Task가 있고, 요청 2 Task는 (B)에서 대기 중](/assets/images/posts/261225-9.png)

<br>

**STEP 5. 도구가 (A)부터 이어서 저장하고 끝난다**

> `도구 Task`
> - `reply = await call.answer`에서 답을 받아 재개
> - `approve()`가 `True`를 돌려주므로 저장
> - `return "저장 완료"`로 끝나고, 기다리던 요청 2 Task가 깨어남

![STEP 5: 도구 Task가 저장하고 종료. READY 큐에는 요청 2 Task가 있고, 대기 중인 Task는 없음](/assets/images/posts/261225-10.png)

<br>

**STEP 6. 요청 2가 도구의 결과를 응답하고 끝난다**

> `요청 2 Task`
> - (B) 바로 다음 줄인 `asked.cancel()`부터 재개
> - 이번에는 `call.task.done()`이 참
> - `return text_result(...)`로 도구의 결과를 응답

![STEP 6: 요청 2 Task가 결과를 응답하고 종료. READY 큐와 대기 칸이 모두 비었고, 콘솔에 저장 완료가 출력됨](/assets/images/posts/261225-11.png)

<br>

## 정리
요청의 수명과 도구 실행의 수명을 분리하면, 응답을 보낸 뒤에도 실행을 멈춰 둘 수 있다. 이때 `Task`는 멈춘 실행을 보관하고, `Future`는 나중에 올 답의 자리를 만든다. `Event`는 질문이 생겼음을 알리고, `ContextVar`는 어느 호출인지 기억한다.

<br>

# MCP 서버 코드 가독성 올리기
이 방식은 잘 동작하지만 읽기 어렵다. 승인 한 번을 이해하려면 `Task`, `Future`, `Event`, `ContextVar`를 모두 알아야 한다.

이 장치들은 왜 필요했을까? **일을 반만 한 상태에서 승인을 묻기 때문**이다. 묻기 전에 한 일이 없다면 하던 자리를 기억할 필요도 없다. 답이 왔을 때 처음부터 다시 실행하면 된다.

<br>

## 도구 역할 분리
글자 입력 도구와 같이, 도구 실행 도중에 권한 허용을 묻는 도구들이 있다. 예를 들면, 글자를 입력하고 나서, 메신저를 전송하는 Enter를 누르기 직전에 전송을 해도되는지 사용자에게 물어보는 경우가 있다.

그래서 작업 도중에 질문하지 않도록 역할을 나눴다. 입력 도구는 전송되는 Enter를 누르지 않고 끝내고, 전송은 키 누르기 도구가 맡는다. 아래 그림의 As-Is는 기존 방식, To-Be는 개선한 방식이다.

![As-Is는 글자 입력 도구가 입력한 뒤에 질문하고, To-Be는 입력 도구가 입력만 하고 끝나며 키 누르기 도구가 질문부터 시작함](/assets/images/posts/261225-12.png)

<br>

이렇게 나누면 권한 허용 응답을 담은 두 번째 요청이 왔을 때 도구를 **어디서부터** 실행하는지가 달라진다. 기존에는 멈춘 자리부터 이어서 실행했지만, 이제는 처음부터 다시 실행한다.

![As-Is는 요청 2가 멈춘 질문 지점부터 이어서 저장하고, To-Be는 요청 2가 처음부터 다시 시작해 답을 확인하고 저장함](/assets/images/posts/261225-13.png)

<br>

## 개선된 미니 MCP 서버 예제 코드
`mcp_base.py`와 `client.py`는 앞의 것을 그대로 쓰고, `server.py`만 바꾼다.

```python
import uuid
from dataclasses import dataclass

import mcp.types as types
from mcp_base import input_required, log, serve, text_result


@dataclass
class Approval:
    asked: str | None = None  # 이미 답을 받은 질문
    reply: types.ElicitResult | None = None  # 그 질문에 대한 사용자의 답
    question: str | None = None  # 새로 물어야 하는 질문

    async def approve(self, question):
        if question == self.asked:
            return self.reply is not None and self.reply.action == "accept"
        self.question = question  # 답이 없으면 질문을 남기고
        return False  # 일단 거절로 도구를 끝낸다


waiting: tuple[str, str] | None = None  # 답을 기다리는 (번호표, 질문)


async def save_tool(approval):
    log("[도구] 시작")
    if not await approval.approve("저장할까요?"):
        return "저장하지 않음"
    log("[도구] 저장")
    return "저장 완료"


async def on_call_tool(ctx, params):
    global waiting
    approval = Approval()
    if params.request_state is None:  # 처음 온 요청
        log("[요청 1] tools/call")
    else:  # 답을 들고 다시 온 요청
        log("[요청 2] tools/call + 답 + 번호표")
        if waiting is None or params.request_state != waiting[0]:
            return text_result("그사이 화면이 바뀌었을 수 있어 실행하지 않음")
        approval.asked = waiting[1]
        approval.reply = (params.input_responses or {}).get("approval")
    waiting = None

    result = await save_tool(approval)  # 항상 처음부터 실행
    if approval.question is None:
        return text_result(result)
    waiting = (uuid.uuid4().hex, approval.question)
    return input_required(approval.question, waiting[0])


serve(on_call_tool)
```
> `server.py`: 답이 오면 도구를 처음부터 다시 실행하는 부분

<br>

실행 결과는 다음과 같다.

```
[요청 1] tools/call
[도구] 시작
[클라이언트] 승인 창: 저장할까요? -> 수락
[요청 2] tools/call + 답 + 번호표
[도구] 시작
[도구] 저장
[클라이언트] 결과: 저장 완료
```

`[도구] 시작`이 두 번 나온다. 도구가 처음부터 다시 실행됐다는 뜻이다.

답이 아직 없으면 `approve()`는 질문을 남기고 **거절**을 돌려준다. 도구는 거절된 것으로 알고 저장하지 않은 채 끝난다. 서버는 이 결과를 버리고, 남겨진 질문을 `InputRequiredResult`로 응답한다.

<br>

### 이벤트 루프로 따라가기
**STEP 1. 요청 1이 도구를 실행하고, 질문을 응답한 뒤 끝난다**

> `요청 1 Task`
> - `on_call_tool()`에서 `save_tool()`을 바로 실행
> - `approve()`가 질문을 남기고 `False`를 돌려주므로, 도구는 저장하지 않고 끝남
> - `return input_required(...)`로 질문을 응답

![STEP 1: 요청 1 Task가 도구를 실행하고, 답이 없어 질문을 응답한 뒤 종료. 이벤트 루프는 비었고 waiting에 번호표와 질문이 남음](/assets/images/posts/261225-14.png)

<br>

**STEP 2. 사용자가 답하는 동안**

> 실행 중인 코드 없음
> - 요청 1은 이미 `return`했고, 멈춰 있는 도구도 없음
> - `waiting`에 번호표와 질문만 남아 있음

![STEP 2: 사용자가 답하는 동안 READY 큐와 대기 칸이 모두 비어 있고, waiting에 번호표와 질문만 남아 있음](/assets/images/posts/261225-15.png)

<br>

**STEP 3. 요청 2가 답을 들고 도구를 처음부터 실행한다**

> `요청 2 Task`
> - `approval`에 답을 넣고 `save_tool()`을 처음부터 다시 실행
> - 이번에는 `approve()`가 `True`를 돌려주므로 저장
> - `return text_result(result)`로 결과를 응답

![STEP 3: 요청 2 Task가 도구를 처음부터 실행하고, 같은 질문의 답이 있어 저장한 뒤 결과를 응답하고 종료. waiting은 None이 됨](/assets/images/posts/261225-16.png)

요청 하나는 Task 하나로 끝난다. 멈춰 있는 것이 없으니 깨울 것도 없다.

<br>

## 주의사항 
코드는 단순해졌지만, 처음부터 다시 실행하는 방식에는 지켜야 할 규칙이 있다.

첫째, **같은 질문일 때만 답을 쓴다.** 기다리는 사이 질문에 담긴 내용이 바뀌었다면 전에 받은 답을 쓰지 않고 새 질문으로 다시 묻는다. 예를 들어 메신저 전송은 질문에 입력칸의 내용을 담아 두어서, 내용이 바뀌면 다시 묻게 된다.

둘째, **그사이 다른 도구가 실행됐으면 답을 버린다.** ERP 화면은 하나라서 `talos`는 lock으로 도구를 한 번에 하나만 실행한다. 기존 방식에서는 승인을 기다리는 도구가 lock을 쥐고 있어서 화면이 바뀌지 않았지만, 이제는 기다리는 동안 다른 도구가 실행될 수 있다. 그래서 도구가 실행될 때마다 `waiting`을 비우고, 번호표가 맞지 않으면 실행하지 않는다.

<br>

## 정리
실행을 멈췄다가 잇는 코드는 길고 이해하기 어렵다. 멈추는 방법을 다듬기 전에, **멈출 필요가 없게 만들 수 있는지** 먼저 점검해보자.
