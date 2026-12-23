///|
/// Reusable reactive building blocks for the fine-grained views.
///
/// The whole page is mounted once; every phase, right-pane view and dynamic region builds a
/// stable frame and lets Luna update only the parts that change. Every dynamic read of a
/// view's data/loading/error/acting signals happens inside a `text_dyn`, `show`, `for_each`,
/// `dyn_class` or `attr_dynamic*` callback, never while a view frame is constructed. This
/// module keeps that pattern in one place so the shell (session list, detail, auth, New
/// form, composer, human files), the four registry views (Providers, MCP, Skills, Toolhost),
/// Proposals, Tools artifacts, Files and Projects do not repeat it.
///
/// Classes come from the existing style modules; no CSS is added here.

///|
/// A reactive text node whose initial value is read untracked. Luna's `text_dyn` calls its
/// getter once while constructing the node; if that happens directly inside a view's render
/// root, the view would subscribe to the signal and rebuild its subtree. The node's own render
/// effect still tracks the getter and updates it in place.
fn reactive_text(content : () -> String) -> DomNode {
  @resource.untracked(fn() { text_dyn(content) })
}

///|
/// A right-pane view frame. Its children are usually static structure plus dynamic nodes
/// returned by the helpers below, so the `section` element itself survives updates.
fn pane_frame(
  id : String,
  class_ : String,
  children : Array[DomNode],
) -> DomNode {
  section(id~, class=class_) <| children
}

///|
/// A right-pane header: static title, optional dynamic count (`count_id == ""` omits it) and
/// an actions row whose buttons carry their own dynamic labels/disabled state.
fn pane_header(
  title : String,
  count_id : String,
  count : () -> String,
  actions : Array[DomNode],
) -> DomNode {
  let children : Array[DomNode] = [
    h2(class=pane_head_title_class()) <| [
      text(title),
    ],
  ]
  if count_id != "" {
    children.push(
      span(id=count_id, class=count_class()) <| [
        reactive_text(count),
      ],
    )
  }
  children.push(div(class=files_actions_class()) <| actions)
  div(class=files_head_class()) <| children
}

///|
/// The label of an idle action button versus its in-flight label. Pure so the same wording
/// rule is used by cards, the Skills import button and the toolhost actions.
fn action_label(active : Bool, idle : String, active_label : String) -> String {
  if active {
    active_label
  } else {
    idle
  }
}

///|
/// One action button with a reactive class, label and disabled state. An empty title omits
/// the `title` attribute; a non-empty title is kept dynamic (the toolhost explains why a
/// control is unavailable).
fn reactive_button(
  id : String,
  class_ : () -> String,
  label : () -> String,
  disabled : () -> Bool,
  on_click : () -> Unit,
  title~ : () -> String = fn() { "" },
  aria_label~ : String = "",
  data_attrs~ : Array[(String, String)] = [],
) -> DomNode {
  let dyn_attrs : Array[(String, AttrValue)] = [
    ("disabled", attr_dynamic_bool(disabled)),
    (
      "title",
      attr_dynamic_opt(fn() {
        let value = title()
        if value == "" {
          None
        } else {
          Some(value)
        }
      }),
    ),
  ]
  if aria_label != "" {
    dyn_attrs.push(("aria-label", attr_static(aria_label)))
  }
  for pair in data_attrs {
    dyn_attrs.push((pair.0, attr_static(pair.1)))
  }
  button(
    id~,
    dyn_class=fn() { class_() },
    on=events().click(fn(_) { on_click() }),
    dyn_attrs~,
  ) <| [
    reactive_text(label),
  ]
}

///|
/// One action button with a static class, reactive label and disabled state (the common
/// case). An empty title omits the `title` attribute; a non-empty title is kept dynamic.
fn action_button(
  id : String,
  class_ : String,
  label : () -> String,
  disabled : () -> Bool,
  on_click : () -> Unit,
  title~ : () -> String = fn() { "" },
  aria_label~ : String = "",
  data_attrs~ : Array[(String, String)] = [],
) -> DomNode {
  reactive_button(
    id,
    fn() { class_ },
    label,
    disabled,
    on_click,
    title~,
    aria_label~,
    data_attrs~,
  )
}

///|
/// One pressable toggle button (the sidebar's Tools / Projects / Proposals / registry
/// switches): its class and `aria-pressed` follow the pressed state, and its label is
/// reactive (the Tools label carries a count once loaded).
fn toggle_button(
  id : String,
  class_ : (Bool) -> String,
  pressed : () -> Bool,
  label : () -> String,
  on_click : () -> Unit,
) -> DomNode {
  button(
    id~,
    dyn_class=fn() { class_(pressed()) },
    dyn_attrs=[("aria-pressed", attr_dynamic(fn() { aria_bool(pressed()) }))],
    on=events().click(fn(_) { on_click() }),
  ) <| [
    reactive_text(label),
  ]
}

///|
/// A block that exists only while `when` is true, with text that keeps updating while it is
/// mounted. `show` + `text_dyn` keep the id/class stable for the whole visible interval.
fn dynamic_hint(
  id : String,
  class_ : String,
  when : () -> Bool,
  message : () -> String,
) -> DomNode {
  show(when, fn() {
    p(id~, class=class_) <| [
      reactive_text(message),
    ]
  })
}

///|
/// The view's error line: shown while the error text is non-empty.
fn error_hint(
  id : String,
  message : () -> String,
  class_~ : String = registry_notice_class(),
) -> DomNode {
  dynamic_hint(id, class_, fn() { message() != "" }, message)
}

///|
/// A hint line (loading, empty, importing) shown while `when` is true.
fn state_hint(
  id : String,
  when : () -> Bool,
  message : () -> String,
  class_~ : String = registry_hint_class(),
) -> DomNode {
  dynamic_hint(id, class_, when, message)
}

///|
/// A list region with a caller-chosen class: the `ul` exists while `when` is true and its rows
/// are reconciled by `for_each` (reference identity), so a refresh changes rows without
/// rebuilding the view. The registry list, the Proposals list and the Tools artifacts list all
/// use this one shape with their own marker classes.
fn[T] card_list(
  id : String,
  class_ : String,
  when : () -> Bool,
  items : () -> Array[T],
  render_item : (T, Int32) -> DomNode,
) -> DomNode {
  show(when, fn() {
    ul(id~, class=class_) <| [
      for_each(items, render_item),
    ]
  })
}

///|
/// The registry list: the shared registry-list class of `card_list`.
fn[T] registry_list(
  id : String,
  when : () -> Bool,
  items : () -> Array[T],
  render_item : (T, Int32) -> DomNode,
) -> DomNode {
  card_list(id, registry_list_class(), when, items, render_item)
}

///|
/// One card `li`: id, class, `data-name` and optional extra static data attributes.
fn list_card(
  id : String,
  class_ : String,
  data_name : String,
  extra_data : Array[(String, String)],
  children : Array[DomNode],
) -> DomNode {
  let dyn_attrs : Array[(String, AttrValue)] = [
    ("data-name", attr_static(data_name)),
  ]
  for pair in extra_data {
    dyn_attrs.push((pair.0, attr_static(pair.1)))
  }
  li(id~, class=class_, dyn_attrs~) <| children
}

///|
/// A card's head row: the name plus any badges the card carries.
fn card_head(name : String, badges : Array[DomNode]) -> DomNode {
  let children : Array[DomNode] = [
    span(class=registry_name_class()) <| [
      text(name),
    ],
  ]
  for badge in badges {
    children.push(badge)
  }
  div(class=registry_head_class()) <| children
}

///|
/// A registry form title. An empty id leaves the title without an id (the Skills import form).
fn form_title(
  id : String,
  message : () -> String,
  class_~ : String = registry_form_title_class(),
) -> DomNode {
  if id == "" {
    p(class=class_) <| [
      reactive_text(message),
    ]
  } else {
    p(id~, class=class_) <| [
      reactive_text(message),
    ]
  }
}

///|
/// A registry form's `div` shell.
fn form_shell(
  id : String,
  children : Array[DomNode],
  class_~ : String = registry_form_class(),
) -> DomNode {
  div(id~, class=class_) <| children
}

///|
/// One text/password field: dynamic value, placeholder and disabled state; `aria-label`
/// always present, `autocomplete` only when supplied. The value is driven by a reading of
/// the editing signal plus a Ref, so an edit switch prefills it while typing does not repaint.
fn form_field(
  id : String,
  type_ : String,
  placeholder : () -> String,
  value : () -> String,
  disabled : () -> Bool,
  aria_label : String,
  on_input : (String) -> Unit,
  autocomplete~ : String = "",
  class_~ : String = registry_field_class(),
) -> DomNode {
  let dyn_attrs : Array[(String, AttrValue)] = [
    ("value", attr_dynamic(value)),
    ("placeholder", attr_dynamic(placeholder)),
    ("disabled", attr_dynamic_bool(disabled)),
    ("aria-label", attr_static(aria_label)),
  ]
  if autocomplete != "" {
    dyn_attrs.push(("autocomplete", attr_static(autocomplete)))
  }
  input(
    id~,
    class=class_,
    type_~,
    on=events().input(fn(ev) {
      on_input(ev.target().as_any()._get("value").to_string())
    }),
    dyn_attrs~,
  )
}

///|
/// One dynamic textarea field (MCP tools JSON). Its value is a DOM property tied to the
/// editing signal plus the Ref; blank is allowed and means `[]` on save.
fn form_textarea(
  id : String,
  placeholder : String,
  value : () -> String,
  disabled : () -> Bool,
  aria_label : String,
  on_input : (String) -> Unit,
  class_~ : String = registry_textarea_class(),
) -> DomNode {
  textarea(
    id~,
    class=class_,
    placeholder~,
    on=events().input(fn(ev) {
      on_input(ev.target().as_any()._get("value").to_string())
    }),
    dyn_attrs=[
      ("value", attr_dynamic(value)),
      ("disabled", attr_dynamic_bool(disabled)),
      ("aria-label", attr_static(aria_label)),
    ],
  ) <| []
}

///|
/// One labelled checkbox row with caller-chosen classes: the checked/disabled state is
/// dynamic while the row, input and label classes stay fixed. The New form's "Run commands"
/// consent and the registry forms share this shape.
fn checkbox_row(
  id : String,
  checked : () -> Bool,
  disabled : () -> Bool,
  aria_label : String,
  label_text : String,
  on_change : (Bool) -> Unit,
  row_class~ : String,
  check_class~ : String,
  label_class~ : String,
) -> DomNode {
  div(class=row_class) <| [
    input(
      id~,
      class=check_class,
      type_="checkbox",
      on=events().change(fn(ev) {
        on_change(ev.target().as_any()._get("checked").to_string() == "true")
      }),
      dyn_attrs=[
        ("checked", attr_dynamic_bool(checked)),
        ("disabled", attr_dynamic_bool(disabled)),
        ("aria-label", attr_static(aria_label)),
      ],
    ),
    label(for_=id, class=label_class) <| [
      text(label_text),
    ],
  ]
}

///|
/// One labelled checkbox row in the registry forms: the checked/disabled state is dynamic,
/// the row/input/label classes stay the registry ones.
fn form_checkbox_row(
  id : String,
  checked : () -> Bool,
  disabled : () -> Bool,
  aria_label : String,
  label_text : String,
  on_change : (Bool) -> Unit,
) -> DomNode {
  checkbox_row(
    id,
    checked,
    disabled,
    aria_label,
    label_text,
    on_change,
    row_class=registry_check_row_class(),
    check_class=registry_check_class(),
    label_class=registry_check_label_class(),
  )
}

///|
/// One labelled `<select>` row. The options come from a getter (so an editing switch can
/// add/remove an unknown stored style); the selected option and the select's value follow
/// the same getter-like value closure. The change handler stays on the row wrapper because
/// change events bubble.
fn form_select_row(
  id : String,
  label_text : String,
  options : () -> Array[String],
  value : () -> String,
  disabled : () -> Bool,
  on_change : (String) -> Unit,
) -> DomNode {
  div(
    class=registry_check_row_class(),
    on=events().change(fn(ev) {
      on_change(ev.target().as_any()._get("value").to_string())
    }),
  ) <| [
    label(for_=id, class=registry_check_label_class()) <| [
      text(label_text),
    ],
    jsx(
      "select",
      [
        ("id", attr_static(id)),
        ("class", attr_static(registry_field_class())),
        ("aria-label", attr_static(label_text)),
        ("disabled", attr_dynamic_bool(disabled)),
        ("value", attr_dynamic(value)),
      ],
      [
        for_each(options, fn(style, _) {
          jsx(
            "option",
            [
              ("value", attr_static(style)),
              ("selected", attr_dynamic_bool(fn() { value() == style })),
            ],
            [text(style)],
          )
        }),
      ],
    ),
  ]
}

///|
/// One labelled `<select>` row whose options carry a separate value and display label (used
/// for the credential mode and the stored-secret selector). The options getter may add/remove
/// entries (for example after a secrets refresh) and the value closure picks the selected one.
fn form_select_labeled_row(
  id : String,
  label_text : String,
  options : () -> Array[(String, String)],
  value : () -> String,
  disabled : () -> Bool,
  on_change : (String) -> Unit,
) -> DomNode {
  div(
    class=registry_check_row_class(),
    on=events().change(fn(ev) {
      on_change(ev.target().as_any()._get("value").to_string())
    }),
  ) <| [
    label(for_=id, class=registry_check_label_class()) <| [
      text(label_text),
    ],
    jsx(
      "select",
      [
        ("id", attr_static(id)),
        ("class", attr_static(registry_field_class())),
        ("aria-label", attr_static(label_text)),
        ("disabled", attr_dynamic_bool(disabled)),
        ("value", attr_dynamic(value)),
      ],
      [
        for_each(options, fn(option, _) {
          jsx(
            "option",
            [
              ("value", attr_static(option.0)),
              ("selected", attr_dynamic_bool(fn() { value() == option.0 })),
            ],
            [text(option.1)],
          )
        }),
      ],
    ),
  ]
}

///|
/// The form action row (Save/Cancel or Import).
fn form_actions(
  children : Array[DomNode],
  class_~ : String = registry_form_actions_class(),
) -> DomNode {
  div(class=class_) <| children
}

///|
/// A form hint line with a reactive text and an id ("" for the id-less Skills import hint).
fn form_hint(
  id : String,
  message : () -> String,
  class_~ : String = registry_form_hint_class(),
) -> DomNode {
  if id == "" {
    p(class=class_) <| [
      reactive_text(message),
    ]
  } else {
    p(id~, class=class_) <| [
      reactive_text(message),
    ]
  }
}

///|
/// The string value used by boolean ARIA attributes (`"true"`/`"false"`). Kept pure so the
/// tabs helper and the tests share one wording rule.
fn aria_bool(value : Bool) -> String {
  if value {
    "true"
  } else {
    "false"
  }
}

///|
/// One tab button: the active state drives its class, `aria-selected` and `aria-current`
/// dynamically, so switching tabs updates the same button in place.
fn tab_button(
  id : String,
  label : String,
  active : () -> Bool,
  class_ : (Bool) -> String,
  on_click : () -> Unit,
) -> DomNode {
  button(
    id~,
    dyn_class=fn() { class_(active()) },
    dyn_attrs=[
      ("role", attr_static("tab")),
      ("aria-selected", attr_dynamic(fn() { aria_bool(active()) })),
      ("aria-current", attr_dynamic(fn() { aria_bool(active()) })),
    ],
    on=events().click(fn(_) { on_click() }),
  ) <| [
    text(label),
  ]
}

///|
/// A tab row: the existing `files-tabs` marker class plus the generic tab buttons.
fn tab_row(class_ : String, tabs : Array[DomNode]) -> DomNode {
  div(class=class_) <| tabs
}
