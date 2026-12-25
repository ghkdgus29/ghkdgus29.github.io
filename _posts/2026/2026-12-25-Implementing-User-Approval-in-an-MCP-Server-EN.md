---
layout: post
author: Hyun 
title: Implementing User Approval in an MCP Server and Improving the Code
date:   2026-12-25 17:04:00 +0900
excerpt: "Implementing user approval in the middle of a tool run, then reworking it into code that is easier to read"
categories:
 - Engineering
 - Python
 - MCP
lang: en
lang_ref: /Implementing-User-Approval-in-an-MCP-Server-KR/
---

# Introduction
This post uses `talos`, an MCP server I built myself, as its running example. `talos` is a Python program that gives Claude Code tools for operating the screens of my company's internal ERP website.

I'll start with how to attach a debugger to an MCP server. Then I'll cover how I implemented user approval in the middle of a tool run, and how I reworked that code to make it easier to read.

<br>

# Debugging an MCP Server
## Setup
First, register the MCP server from your project folder with the command below.

```bash
claude mcp add --scope local talos -- uv run --project /path/to/talos --with debugpy python -m debugpy --listen 5678 -m talos mcp
```

Next, add a configuration to `launch.json` so that VSCode can attach to this server.

```json
{
    "version": "0.2.0",
    "configurations": [
        {
            // ...
        },
        {
            "name": "Attach to talos mcp (5678)",
            "type": "debugpy",
            "request": "attach",
            "connect": { "host": "127.0.0.1", "port": 5678 },
            "justMyCode": true
        }
    ]
}
```

Now open a Claude Code session and launch the configuration you just added from Run and Debug in VSCode. You can set breakpoints in the MCP server's source and debug it.

<br>

## Breaking Down the Command
The registration command is interpreted from left to right. Each program reads only its own part and hands the rest to the next program.

![claude, uv, python, debugpy, and talos each read their own part of the registration command in turn and pass the rest along](/assets/images/posts/261225-17.png)

`--scope local talos` registers this MCP server for my use only, in this project only. With user scope, the debug server would start in my other projects too, so I limited it to local.

`--project /path/to/talos` finds the `pyproject.toml` at that path and uses that project's `.venv`, while `--with debugpy` adds the `debugpy` package for this run only.

<br>

## How the Debugging Setup Fits Together
Claude Code exchanges MCP messages over stdin/stdout, while VSCode exchanges debugger messages through the debugpy adapter on port 5678.

![Claude Code connects over stdin/stdout and VSCode connects through the debugpy adapter on port 5678, both to the same server process](/assets/images/posts/261225-18.png)

<br>

# Pausing a Tool to Wait for User Approval
A read-only tool is simple: it receives a request, runs, and responds with the result. A save tool, on the other hand, needs the user's approval. It has to stop partway through and ask, "Save?"

But under the latest MCP spec, the server can't send a request to the client on its own. So how can a tool that is already running pause and then pick up where it left off?

<br>

## Client and Server
![Claude Code (MCP client), talos mcp (MCP server), and the ERP screen connected in sequence, with Claude Code and talos mcp communicating over stdin/stdout](/assets/images/posts/261225-19.png)

An MCP server mainly handles two kinds of requests. `tools/list` asks for each tool's name, description, and parameter schema; the implementation is not returned. `tools/call` looks up a tool by name, runs it, and returns the result.

Going the other way, the feature that lets an MCP server ask the user something through the client is called elicitation. The approval covered in this post is one example.

<br>

## Two Ways to Ask for Approval
In older versions of MCP, the server asks the client back while it is still processing a request.

![Older spec: while processing tools/call, talos sends Claude Code a "Save?" request, receives an accept, and then responds with "Saved"](/assets/images/posts/261225-20.png)

With the Python SDK, you call `elicit_form()` and wait for the answer.

```python
async def on_call_tool(ctx, params):
    reply = await ctx.session.elicit_form(  # waits here until the answer arrives
        message="Save?",
        requested_schema={"type": "object", "properties": {}},
        related_request_id=ctx.request_id,
    )
    text = "Saved" if reply.action == "accept" else "Not saved"
    return types.CallToolResult(content=[types.TextContent(type="text", text=text)])
```

`requested_schema` defines the input fields shown in the approval prompt. Leave it empty and the prompt only asks the user to accept or decline.

If you run this code over a connection that uses the newer version, you get the error below, because the server has no channel for sending a request first.

```
MCPError: Cannot send 'elicitation/create': this transport context has no back-channel for server-initiated requests.
```

<br>

In newer versions of MCP (2026-07-28 and later), the server returns the question as its response and waits for the client to come back with the answer.

![2026-07-28 spec: the first request ends with a question and ticket abc as its response, the tool stays paused, and the save completes when a second request arrives with the accept and the ticket](/assets/images/posts/261225-21.png)

This time, the same question is wrapped in an `InputRequiredResult` and **returned**.

```python
return types.InputRequiredResult(
    input_requests={"approval": types.ElicitRequest(params=types.ElicitRequestFormParams(...))},
    request_state="abc",  # ticket
)
```

The client sends the same `tools/call` again, with the answer in `input_responses["approval"]` and the ticket in `request_state`. The ticket is used to work out which tool run the second request is answering.

**What to do with the tool that was already running** is up to the server. If you pause the tool and resume it later, as this chapter does, there are two requests but the **tool runs only once**.

<br>

## Mini MCP Server Example
To illustrate this structure, I built a mini MCP server that keeps only the relevant parts of `talos`. It uses the MCP Python SDK (`mcp` 2.3.0) and handles only connections that use the newer version.

```python
import asyncio
import sys

import mcp.types as types
from mcp.server.lowlevel import Server
from mcp.server.stdio import stdio_server


def log(message):
    print(message, file=sys.stderr)  # stdout carries the MCP messages, so don't write to it


def text_result(text):
    return types.CallToolResult(content=[types.TextContent(type="text", text=text)])


def input_required(question, state):
    form = types.ElicitRequestFormParams(
        message=question,
        requested_schema={"type": "object", "properties": {}},  # no input fields, just accept/decline
    )
    return types.InputRequiredResult(
        input_requests={"approval": types.ElicitRequest(params=form)},
        request_state=state,  # ticket
    )


async def on_list_tools(ctx, params):
    tool = types.Tool(name="save", description="Save the current draft", input_schema={"type": "object"})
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
    task: asyncio.Task | None = None  # the running tool
    asked: asyncio.Event = field(default_factory=asyncio.Event)  # "a question came up"
    question: str = ""
    answer: asyncio.Future | None = None  # where the user's answer (ElicitResult) will go


current: ContextVar[Call] = ContextVar("current")  # the call that started the current tool
parked: dict[str, Call] = {}  # ticket -> call waiting for approval


async def approve(question):
    call = current.get()
    call.question = question
    call.answer = asyncio.get_running_loop().create_future()
    call.asked.set()
    log("[tool] waiting for approval")
    reply = await call.answer  # (A) where the tool pauses
    return reply is not None and reply.action == "accept"


async def save_tool():
    log("[tool] operate the screen")
    await asyncio.sleep(0.1)
    if not await approve("Save?"):
        return "Not saved"
    log("[tool] resume and save")
    return "Saved"


async def on_call_tool(ctx, params):
    call = parked.pop(params.request_state, None)
    if call is None:  # first request
        log("[request 1] tools/call")
        call = Call()
        current.set(call)
        call.task = asyncio.create_task(save_tool())
    else:  # request that came back with the answer
        log("[request 2] tools/call + answer + ticket")
        reply = (params.input_responses or {}).get("approval")
        call.answer.set_result(reply)
    return await until_done_or_asked(call)


async def until_done_or_asked(call):
    asked = asyncio.create_task(call.asked.wait())
    # (B) either the tool finishes or a question comes up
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
> `server.py`: pauses the tool and waits for approval

<br>

```python
import asyncio
import sys

import mcp.types as types
from mcp import Client, StdioServerParameters


async def on_elicit(ctx, params):  # Claude Code would show the approval prompt here
    print("[client] approval prompt:", params.message, "-> accept")
    return types.ElicitResult(action="accept")


async def main():
    server = StdioServerParameters(command=sys.executable, args=["server.py"])
    async with Client(server, elicitation_callback=on_elicit) as client:
        result = await client.call_tool("save")  # called only once
        print("[client] result:", result.content[0].text)


asyncio.run(main())
```
> `client.py`: an MCP client standing in for Claude Code

<br>

Put the three files in the same folder and run the client to get the following output.

```bash
uv run --with mcp==2.3.0 python client.py
```

```
[request 1] tools/call
[tool] operate the screen
[tool] waiting for approval
[client] approval prompt: Save? -> accept
[request 2] tools/call + answer + ticket
[tool] resume and save
[client] result: Saved
```

`call_tool()` was called only once, yet the server received two requests. The key is to **run the tool in a separate Task from the request**. That way, the tool survives even after the request ends.

<br>

### Following Along in the Event Loop
I covered how Tasks and Futures get woken up in [my mini event loop post](/Building-Your-Own-Event-Loop-EN/). I've left out the Tasks and Futures that `asyncio.wait`, `asyncio.sleep`, and the MCP SDK create internally.

In the code, (A) is where the tool waits for the user's answer, and (B) is where the request waits for the tool. Each figure below shows the state at the moment that STEP ends. A Task in READY will run soon, while a waiting Task runs only after something else wakes it up.

<br>

**STEP 1. Request 1 starts the tool and pauses at (B)**

> `Request 1 Task`
> - Runs `on_call_tool()`
> - Puts the Tool Task in READY with `create_task(save_tool())`
> - Yields control at (B) `await asyncio.wait(...)` in `until_done_or_asked()`

![STEP 1: The Request 1 Task creates the Tool Task and pauses. The Tool Task is in the event loop's READY queue, and the Request 1 Task is waiting at (B)](/assets/images/posts/261225-22.png)

<br>

**STEP 2. The tool needs approval and pauses at (A)**

> `Tool Task`
> - Runs `save_tool()`
> - `approve()` creates an empty Future in `call.answer` to hold the answer, and wakes the Request 1 Task with `call.asked.set()`
> - Yields control at (A) `await call.answer`

![STEP 2: The Tool Task asks for approval and pauses. The Request 1 Task is in the READY queue, and the Tool Task is waiting at (A) on a Future that isn't done](/assets/images/posts/261225-23.png)

<br>

**STEP 3. Request 1 responds with the question and ends**

> `Request 1 Task`
> - Resumes from `asked.cancel()`, the line right after (B)
> - Stores the paused tool under its ticket with `parked[state] = call`
> - Responds with the question via `return input_required(...)`

![STEP 3: The Request 1 Task responds with the question and ends. The READY queue is empty, the Tool Task is still waiting at (A), and the Call in parked points to the Tool Task](/assets/images/posts/261225-24.png)

The Request 1 Task is gone, but the Tool Task, its local variables, and the screen it had open are all still there.

<br>

**STEP 4. Request 2 finds the Call by its ticket and fills in the answer**

> `Request 2 Task`
> - Takes out the paused `Call` with `parked.pop(...)`, the first line of `on_call_tool()`
> - Fills in the answer with `call.answer.set_result(reply)`, which wakes the Tool Task
> - Yields control at (B), just like Request 1

![STEP 4: The Request 2 Task puts the answer into the Future and pauses. The Tool Task is in the READY queue, and the Request 2 Task is waiting at (B)](/assets/images/posts/261225-25.png)

<br>

**STEP 5. The tool picks up from (A), saves, and ends**

> `Tool Task`
> - Receives the answer at `reply = await call.answer` and resumes
> - Saves, since `approve()` returns `True`
> - Ends with `return "Saved"`, which wakes the Request 2 Task that was waiting for it

![STEP 5: The Tool Task saves and ends. The Request 2 Task is in the READY queue, and no Task is waiting](/assets/images/posts/261225-26.png)

<br>

**STEP 6. Request 2 responds with the tool's result and ends**

> `Request 2 Task`
> - Resumes from `asked.cancel()`, the line right after (B)
> - This time `call.task.done()` is true
> - Responds with the tool's result via `return text_result(...)`

![STEP 6: The Request 2 Task responds with the result and ends. The READY queue and the waiting area are both empty, and the console shows "Saved"](/assets/images/posts/261225-27.png)

<br>

## Summary
Once you separate the lifetime of a request from the lifetime of a tool run, you can keep the run paused even after the response has been sent. The `Task` holds the paused run, and the `Future` reserves a place for the answer that will come later. The `Event` signals that a question has come up, and the `ContextVar` remembers which call it belongs to.

<br>

# Making the MCP Server Code Easier to Read
This approach works well, but it's hard to read. To understand a single approval, you need to know `Task`, `Future`, `Event`, and `ContextVar`.

Why was all this machinery necessary? Because **the tool asks for approval when its work is only half done**. If nothing has been done before asking, there's no place to remember. When the answer arrives, you can simply run the tool again from the beginning.

<br>

## Splitting the Tools' Responsibilities
Some tools, like the text input tool, ask for permission in the middle of a run. For example, after typing a message into the messenger, the tool asks the user whether it's okay to send it, right before pressing the Enter that would send it.

So I split the responsibilities so that no tool has to ask a question partway through its work. The text input tool finishes without pressing the Enter that sends the message, and the key press tool takes care of sending. In the figure below, As-Is is the original approach and To-Be is the improved one.

![As-Is, the text input tool asks after typing; To-Be, the text input tool only types and finishes, and the key press tool starts by asking](/assets/images/posts/261225-28.png)

<br>

With this split, what changes is **where** the tool starts running when the second request arrives with the user's approval. Previously it resumed from where it had paused; now it runs again from the beginning.

![As-Is, request 2 resumes from the question where the tool paused and saves; To-Be, request 2 starts over from the beginning, checks the answer, and saves](/assets/images/posts/261225-29.png)

<br>

## Improved Mini MCP Server Example
`mcp_base.py` and `client.py` stay the same as before. Only `server.py` changes.

```python
import uuid
from dataclasses import dataclass

import mcp.types as types
from mcp_base import input_required, log, serve, text_result


@dataclass
class Approval:
    asked: str | None = None  # the question that has already been answered
    reply: types.ElicitResult | None = None  # the user's answer to that question
    question: str | None = None  # a new question that needs to be asked

    async def approve(self, question):
        if question == self.asked:
            return self.reply is not None and self.reply.action == "accept"
        self.question = question  # no answer yet, so leave the question behind
        return False  # and end the tool as if declined for now


waiting: tuple[str, str] | None = None  # (ticket, question) waiting for an answer


async def save_tool(approval):
    log("[tool] start")
    if not await approval.approve("Save?"):
        return "Not saved"
    log("[tool] save")
    return "Saved"


async def on_call_tool(ctx, params):
    global waiting
    approval = Approval()
    if params.request_state is None:  # first request
        log("[request 1] tools/call")
    else:  # request that came back with the answer
        log("[request 2] tools/call + answer + ticket")
        if waiting is None or params.request_state != waiting[0]:
            return text_result("Not run: the screen may have changed in the meantime")
        approval.asked = waiting[1]
        approval.reply = (params.input_responses or {}).get("approval")
    waiting = None

    result = await save_tool(approval)  # always runs from the beginning
    if approval.question is None:
        return text_result(result)
    waiting = (uuid.uuid4().hex, approval.question)
    return input_required(approval.question, waiting[0])


serve(on_call_tool)
```
> `server.py`: runs the tool again from the beginning when the answer arrives

<br>

The output looks like this.

```
[request 1] tools/call
[tool] start
[client] approval prompt: Save? -> accept
[request 2] tools/call + answer + ticket
[tool] start
[tool] save
[client] result: Saved
```

`[tool] start` appears twice, which means the tool ran again from the beginning.

If there's no answer yet, `approve()` leaves the question behind and returns a **decline**. The tool assumes it was declined and ends without saving. The server discards that result and responds with the leftover question as an `InputRequiredResult`.

<br>

### Following Along in the Event Loop
**STEP 1. Request 1 runs the tool, responds with the question, and ends**

> `Request 1 Task`
> - Runs `save_tool()` directly inside `on_call_tool()`
> - `approve()` leaves the question behind and returns `False`, so the tool ends without saving
> - Responds with the question via `return input_required(...)`

![STEP 1: The Request 1 Task runs the tool, finds no answer, responds with the question, and ends. The event loop is empty, and the ticket and question remain in waiting](/assets/images/posts/261225-30.png)

<br>

**STEP 2. While the user is answering**

> No code is running
> - Request 1 has already `return`ed, and there is no paused tool
> - Only the ticket and the question remain in `waiting`

![STEP 2: While the user is answering, the READY queue and the waiting area are both empty, and only the ticket and question remain in waiting](/assets/images/posts/261225-31.png)

<br>

**STEP 3. Request 2 brings the answer and runs the tool from the beginning**

> `Request 2 Task`
> - Puts the answer in `approval` and runs `save_tool()` again from the beginning
> - Saves, since `approve()` returns `True` this time
> - Responds with the result via `return text_result(result)`

![STEP 3: The Request 2 Task runs the tool from the beginning, finds an answer to the same question, saves, responds with the result, and ends. waiting becomes None](/assets/images/posts/261225-32.png)

Each request is handled by a single Task from start to finish. Nothing is paused, so there's nothing to wake up.

<br>

## Caveats
The code is simpler now, but running the tool again from the beginning comes with rules to follow.

First, **use an answer only for the same question.** If what the question contains has changed while waiting, don't use the earlier answer; ask again with the new question. For example, when sending a messenger message, the question includes the contents of the input field, so if the contents change, the user is asked again.

Second, **discard the answer if another tool has run in the meantime.** There is only one ERP screen, so `talos` uses a lock to run one tool at a time. In the original approach, the tool waiting for approval held the lock, so the screen couldn't change. Now, other tools can run during the wait. That's why `waiting` is cleared every time a tool runs, and nothing is executed if the ticket doesn't match.

<br>

## Summary
Code that pauses a run and resumes it later is long and hard to follow. Before refining how you pause, first check **whether you can remove the need to pause at all**.
