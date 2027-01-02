# 横取りを無くした版の設計の理由

PicoRubyとmrubyの関数やmacroを差し替えずに速さを保つために、何を選び、何を選ばなかったか。
測り方は [docs/development.md](../docs/development.md#measuring) にある。

## 1. socketのmoveでは、VMの全objectを見て回らない

`MRB_NO_BOXING` では、mrubyは参照の側に持つ型を見る。そのため `move: true` の後に残った参照は、moveのたびにVMの全objectを見て直す(`src/share.c` の `ractor_moved_from_references`)。objectが多いほど遅い。

serverは接続ごとにsocketをmoveするので、そこでは省く。`accept` したsocketは相手の住所を `@remote_host` に持つが、moveするsocketの変数にあるStringは、moveせずcopyで渡す。だから残った参照を直す必要が無い。渡す前に取り出した住所などのStringは、渡した後も元の側で使える。

| 選ばなかった案 | 理由 |
|---|---|
| 渡す時に `@remote_host` を凍らせる | 受け取った側で書き換えられなくなる。他の変数には効かない |
| `moved: :fast` | 残った参照が空のStringに見える |
| `MRB_WORD_BOXING` | 利用者のbuild全体の設定。64 bitでは大きい整数の計算とAOTが遅い |

## 2. 変わっていないclassと定数は、`Ractor.new` のたびに送り直さない

mainのRactorで `Ractor.new` すると、blockが届くclassが要る。それを毎回読み直して送ると、classが大きいほど遅い。そこで、送ったclassと定数が変わったかを先に調べ、同じなら前に送った物を使う(`src/code.c` の `as_before_p`)。変わらない定数の共有できるかの確認と複製も省く。

## 3. estallocのlockは、待つ間を倍に伸ばす

estallocのbuildでは全部のVMが1つのheapとlockを使う。VMごとにheapを分けるには `mrb_basic_alloc_func` を差し替えるしかなく、公開の口は1つのlockだけ。そこで待ち方で工夫する(`ports/posix/hal.c`)。lockを持つのは一瞬なので、寝て起こされるより、少し離れて見直す方が速い。

| 選ばなかった案 | 理由 |
|---|---|
| mutexで寝る | 寝て起きる手間が、lockを持つ時間よりずっと長い |
| 休まず見続ける | 働いている側からcacheの行を奪い合う |
| 待つ上限(`HEAP_AWAY_MAX`)をもっと長く | 全体は速くなるが、1回の最悪の待ちが伸びる |

ESP32とRP2350のlockは別(`ports/esp32`、`ports/rp2350`)。

## 4. VMをRactorごとに持つboardでは、写しを減らし、空きを待つ

ESP32の既定では、Ractorは1つのcoreを交代で使い、1つのheapを分け合う。同時に始まると、全員がVMを開いて定数の写しを作り、誰も終わらないうちにheapが尽きる。2つを合わせて防ぐ。片方だけでは足りない。

- **定数は読む時に写す**(`src/code.c` の `install_later`): messageが `LATER_MIN` 以上の定数は、mrubyの `Module#autoload` で登録だけして、初めて読む時に写す。`defined?`、`constants`、同じ名前の外側の定数との順は、先に写した時と同じ。
- **空きを待つ**(`src/room.c`): VMを開く事と大きいmessageを読む事は1つずつ行い、空きが無ければ、働いている他のRactorが終わるのを待つ。自分も何かを待っているRactorは待たない。互いに待って止まるため。`ROOM_PATIENCE_US` の間誰も終わらなければ先へ進み、足りなければ `NoMemoryError` になる。

threadのstackもRAMを使う。FreeRTOSでは、終わったtaskのstackはそのcoreが暇になるまで戻らないので、threadを作れない時も少し待って試し直す。

大きい表を全員が読むなら、写しの要らない `Ractor::Table` がよい。

## 5. VMを共有する時は、多く使ったRactorを片付けてから終わりを知らせる

VMは自分のゴミしか集められない。共有VMは、Ractorが終わった後に動く物が無いと、その残りを持ったままになり、他のVMがRAM不足になる。そこで、heapの一定の割合(`MUCH_OF_HEAP`)より多く使ったRactorの終わりでは、GCをしてから他に知らせる(`src/guest.c` の `ractor_guest_end`)。estallocのbuildだけ。

mainのVMのゴミも、他のVMのGCでは片付かない。定数に大きい表を作ったら、最初の `Ractor.new` の前に `GC.start` を呼ぶと空きが増える。

## 6. はまりやすい所

- VMの確保(estalloc)と `ractor_malloc` は別の物。長い凍ったStringの中身はVMの確保なので、同じ口で返す(`src/table.c`)。
- Ractorの中で呼んでよいのは、どのbuildにもあるmethodだけ。例えば `proc` は `mruby-proc-ext` のmethodで、RP2350のbuildには無い。`Proc.new` を使う。
- RAMが尽きた後に例外を組み立てる時も、確保は失敗する。`mrb_protect_error` の外で確保すると、processごと落ちる。
- Ruby 3.3からは、`eval` したfileの中の相対pathは解けない。`esp32/gems.rb` は `MRUBY_ROOT` から書く。
- gccは32 bitで、各objectに自分の部品 `__x86.get_pc_thunk.*` を入れる。`test/untouched.rb` はこれを数えない。
