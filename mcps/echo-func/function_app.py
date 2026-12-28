import azure.functions as func
import datetime
import json
import logging

app = func.FunctionApp()


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="hello_mcp",
    description="Hello world.",
    toolProperties="[]",
)
def mcp_trigger(context):
    return "Hello I am MCPTool!"