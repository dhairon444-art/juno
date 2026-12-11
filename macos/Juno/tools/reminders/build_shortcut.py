#!/usr/bin/env python3
"""Build the "Juno Reminders" helper shortcut (unsigned plist).

Usage: python3 build_shortcut.py OUT.shortcut   then   shortcuts sign -m anyone -i OUT -o SIGNED

The shortcut takes a JSON dictionary as input (shortcuts run "Juno Reminders" -i file.json)
and does one of these, chosen by "op":

  {"op":"tag",     "title":T, "tags":[...]}          set the real Reminders tags of open reminder T
                                                     (replaces its tag set; pass the full set)
  {"op":"parent",  "title":T, "parent":P}            make open reminder T a subtask of open reminder P
  {"op":"create",  "title":T, "parent":P, "tags":[]} create a new reminder T as a subtask of P, with tags
  {"op":"addtags"|"removetags", "title":T, "tags":[...]}   AddOrRemoveTagsAppIntent (fallback for tag)
  {"op":"move",    "title":T, "parent":P}            MoveRemindersToParentReminderAppIntent (fallback for parent)
  {"op":"inspect", "title":T}                        print tags and parent of open reminder T

Reminders are found with Find Reminders (title is T, not completed). The action only runs
when exactly one open reminder has that title (and exactly one parent); otherwise the
shortcut prints "ERR ..." and changes nothing. Output is a short text line.

Tags and parent are applied with the Reminders App Intents UpdateReminderAppIntent and
TTRCreateReminderAppIntent (RemindersAppIntents.framework), which run in the background.
"""
import plistlib
import sys
import uuid

REM = {"TeamIdentifier": "0000000000", "BundleIdentifier": "com.apple.reminders",
       "Name": "Reminders", "ActionRequiresAppInstallation": True}

actions = []


def U():
    return str(uuid.uuid4()).upper()


def out(uid, name):
    return {"Value": {"OutputUUID": uid, "Type": "ActionOutput", "OutputName": name},
            "WFSerializationType": "WFTextTokenAttachment"}


def tok(*parts):
    """Text made of literal strings and (uuid, name) action outputs."""
    s, att = "", {}
    for p in parts:
        if isinstance(p, tuple):
            att["{%d, 1}" % len(s)] = {"OutputUUID": p[0], "Type": "ActionOutput", "OutputName": p[1]}
            s += "￼"
        else:
            s += p
    return {"Value": {"string": s, "attachmentsByRange": att}, "WFSerializationType": "WFTextTokenString"}


def add(ident, params, uid=None):
    uid = uid or U()
    params = dict(params)
    params["UUID"] = uid
    actions.append({"WFWorkflowActionIdentifier": ident, "WFWorkflowActionParameters": params})
    return uid


def dict_value(dict_uid, key):
    return add("is.workflow.actions.getvalueforkey", {
        "WFInput": out(dict_uid, "Dictionary"), "WFDictionaryKey": key,
        "WFGetDictionaryValueType": "Value"})


def find_open(title_uid):
    return add("is.workflow.actions.filter.reminders", {
        "WFContentItemFilter": {"Value": {
            "WFActionParameterFilterPrefix": 1,
            "WFContentPredicateBoundedDate": False,
            "WFActionParameterFilterTemplates": [
                {"Operator": 4, "Property": "Title", "Removable": True,
                 "Values": {"Unit": 4, "String": tok((title_uid, "Dictionary Value"))}},
                {"Operator": 4, "Property": "Is Completed", "Removable": True,
                 "Values": {"Bool": False}},
            ]}, "WFSerializationType": "WFContentPredicateTableTemplate"}})


def count(uid):
    return add("is.workflow.actions.count", {"WFCountType": "Items", "Input": out(uid, "Reminders")})


def if_start(gid, input_param, cond, **vals):
    p = {"GroupingIdentifier": gid, "WFControlFlowMode": 0, "WFCondition": cond, "WFInput": {
        "Type": "Variable", "Variable": input_param}}
    p.update(vals)
    add("is.workflow.actions.conditional", p)


def if_else(gid):
    add("is.workflow.actions.conditional", {"GroupingIdentifier": gid, "WFControlFlowMode": 1})


def if_end(gid):
    add("is.workflow.actions.conditional", {"GroupingIdentifier": gid, "WFControlFlowMode": 2})


def output(text):
    add("is.workflow.actions.output", {"WFOutput": text, "WFNoOutputSurfaceBehavior": "Respond"})


def if_count_is_one(cnt_uid):
    g = U()
    if_start(g, out(cnt_uid, "Count"), 4, WFNumberValue="1")
    return g


# --- input
d = add("is.workflow.actions.detect.dictionary", {
    "WFInput": {"Value": {"Type": "ExtensionInput"}, "WFSerializationType": "WFTextTokenAttachment"}})
op = dict_value(d, "op")
title = dict_value(d, "title")
found = find_open(title)
n = count(found)


def branch(name, body):
    g = U()
    if_start(g, out(op, "Dictionary Value"), 4, WFConditionalActionString=name)
    body()
    if_end(g)


def body_tag():
    tags = dict_value(d, "tags")
    g = if_count_is_one(n)
    add("com.apple.reminders.UpdateReminderAppIntent", {
        "AppIntentDescriptor": dict(REM, AppIntentIdentifier="UpdateReminderAppIntent"),
        "target": out(found, "Reminders"), "tags": out(tags, "Dictionary Value")})
    output(tok("OK tag ", (title, "Dictionary Value")))
    if_else(g)
    output(tok("ERR tag matches=", (n, "Count"), " ", (title, "Dictionary Value")))
    if_end(g)


def body_parent():
    ptitle = dict_value(d, "parent")
    pfound = find_open(ptitle)
    pn = count(pfound)
    g = if_count_is_one(n)
    g2 = if_count_is_one(pn)
    add("com.apple.reminders.UpdateReminderAppIntent", {
        "AppIntentDescriptor": dict(REM, AppIntentIdentifier="UpdateReminderAppIntent"),
        "target": out(found, "Reminders"), "parent": out(pfound, "Reminders")})
    output(tok("OK parent ", (title, "Dictionary Value")))
    if_else(g2)
    output(tok("ERR parent matches=", (pn, "Count")))
    if_end(g2)
    if_else(g)
    output(tok("ERR child matches=", (n, "Count")))
    if_end(g)


def body_create():
    ptitle = dict_value(d, "parent")
    tags = dict_value(d, "tags")
    pfound = find_open(ptitle)
    pn = count(pfound)
    g = if_count_is_one(pn)
    add("com.apple.reminders.TTRCreateReminderAppIntent", {
        "AppIntentDescriptor": dict(REM, AppIntentIdentifier="TTRCreateReminderAppIntent"),
        "title": tok((title, "Dictionary Value")),
        "tags": out(tags, "Dictionary Value"),
        "parentReminder": out(pfound, "Reminders")})
    output(tok("OK create ", (title, "Dictionary Value")))
    if_else(g)
    output(tok("ERR parent matches=", (pn, "Count")))
    if_end(g)


def body_inspect():
    t = add("is.workflow.actions.properties.reminders", {
        "WFContentItemPropertyName": "Tags", "WFInput": out(found, "Reminders")})
    p = add("is.workflow.actions.properties.reminders", {
        "WFContentItemPropertyName": "Parent Reminder", "WFInput": out(found, "Reminders")})
    output(tok("matches=", (n, "Count"), " tags=", (t, "Tags"), " parent=", (p, "Parent Reminder")))


def body_tags_op(operation):
    def body():
        tags = dict_value(d, "tags")
        g = if_count_is_one(n)
        add("com.apple.reminders.AddOrRemoveTagsAppIntent", {
            "AppIntentDescriptor": dict(REM, AppIntentIdentifier="AddOrRemoveTagsAppIntent"),
            "operation": operation,
            "reminders": out(found, "Reminders"), "tags": out(tags, "Dictionary Value")})
        output(tok("OK " + operation + "tags ", (title, "Dictionary Value")))
        if_else(g)
        output(tok("ERR " + operation + "tags matches=", (n, "Count"), " ", (title, "Dictionary Value")))
        if_end(g)
    return body


def body_move():
    ptitle = dict_value(d, "parent")
    pfound = find_open(ptitle)
    pn = count(pfound)
    g = if_count_is_one(n)
    g2 = if_count_is_one(pn)
    add("com.apple.reminders.MoveRemindersToParentReminderAppIntent", {
        "AppIntentDescriptor": dict(REM, AppIntentIdentifier="MoveRemindersToParentReminderAppIntent"),
        "reminders": out(found, "Reminders"), "position": "bottom",
        "parentReminder": out(pfound, "Reminders")})
    output(tok("OK move ", (title, "Dictionary Value")))
    if_else(g2)
    output(tok("ERR parent matches=", (pn, "Count")))
    if_end(g2)
    if_else(g)
    output(tok("ERR child matches=", (n, "Count")))
    if_end(g)


branch("tag", body_tag)
branch("addtags", body_tags_op("add"))
branch("removetags", body_tags_op("remove"))
branch("move", body_move)
branch("parent", body_parent)
branch("create", body_create)
branch("inspect", body_inspect)
output(tok("ERR unknown op ", (op, "Dictionary Value")))

wf = {
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowClientVersion": "4018.0.4",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4282601983, "WFWorkflowIconGlyphNumber": 61704},
    "WFWorkflowActions": actions,
    "WFWorkflowHasOutputFallback": False,
    "WFWorkflowOutputContentItemClasses": [],
    "WFWorkflowInputContentItemClasses": ["WFStringContentItem", "WFGenericFileContentItem",
                                          "WFDictionaryContentItem"],
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": [],
    "WFQuickActionSurfaces": [],
    "WFWorkflowHasShortcutInputVariables": True,
}
with open(sys.argv[1], "wb") as f:
    plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
print("wrote", sys.argv[1], len(actions), "actions")
