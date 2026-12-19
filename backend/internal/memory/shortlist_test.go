package memory

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

// A deliberately exhaustive oracle, including the original tie breakers and
// reversible privacy filters. Keep it separate from both optimizations.
func TestAcceleratedRankingMatchesCompleteIndex(t *testing.T) {
	db := retrievalDB(t)
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	for i := range 870 {
		device := "phone"
		if i%9 == 0 {
			device = "second"
		}
		text := "早餐喜欢燕麦咖啡"
		if i%19 == 0 {
			text += " 西湖龙井"
		}
		if i%7 == 0 {
			text += " 运动 散步"
		}
		if i%14 == 0 {
			text += " 铁观音"
		}
		if i%73 == 0 {
			text += " 唯一记录"
		}
		if i%4 == 0 {
			text += " englishmatch"
		}
		if i == 30 {
			text += " 稀有词"
		}
		if i == 869 {
			text += " 只在一台设备"
		}
		e := Entry{ID: fmt.Sprintf("row-%d", i), Text: fmt.Sprintf("%s %d", text, i)}
		expires := int64(0)
		if i%13 == 0 {
			expires = 1000
		}
		_, err = tx.Exec(`INSERT INTO memories(id,owner,category,body,state,version,updated,priority,private,archived,tentative,local_only,expires)
            VALUES(?,?,'memory',?,'confirmed',1,?,?,?,?,?,?,?)`,
			e.ID, device, e.Text, time.Unix(int64(i/8), 0).UTC().Format(time.RFC3339), i%6, i%5 == 0, i%11 == 0, i%41 == 0, i%17 == 0, expires)
		if err != nil {
			t.Fatal(err)
		}
		if err = index(tx, e); err != nil {
			t.Fatal(err)
		}
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	words := []string{"不存在的词", "我喜欢燕麦咖啡吗", "早餐 西湖龙井", "喜欢 稀有词", "铁观音 早餐 咖啡 散步",
		"Englishmatch 早餐", "唯一记录 散步", "运动 西湖龙井 铁观音", "兴趣爱好 只在一台设备", "西湖龙井 我喜欢 燕麦 咖啡 运动 稀有词",
		"早餐 06", "我上次说喜欢燕麦咖啡还是西湖龙井？", "一天 一天 外星人",
		"请帮我回忆一下我早餐喜欢燕麦咖啡吗？根据我之前讲过的话简单解释一下，没说过就别猜。",
		"我在家里喝的西湖龙井和早餐时喝的咖啡有什么区别，你有什么记录可以参考？",
		"我喜欢燕麦咖啡，然而在存档的所有早餐里面是不是只有少数才包含稀有词？",
		"这个问题很长，明明没有一条内容能够直接匹配，在这种条件下还能返回正确结果吗？"}
	var long strings.Builder
	for i := range 65 {
		fmt.Fprintf(&long, "z%d ", i)
		if i == 15 || i == 16 || i == 62 || i == 63 || i == 64 {
			words = append(words, "早餐 "+long.String()+" 西湖龙井")
		}
	}
	for _, owner := range []string{"phone", "second"} {
		for _, local := range []bool{false, true} {
			for _, q := range words {
				tokens := terms(q, 64)
				keys, _ := json.Marshal(tokens)
				rows, err := db.Query(`WITH hits AS(
                    SELECT id,count(*) AS score FROM memory_terms WHERE owner=?1 AND term IN(SELECT value FROM json_each(?2)) GROUP BY id
                ) SELECT m.body FROM hits h CROSS JOIN memories m WHERE m.id=h.id AND m.owner=?1 AND `+eligibleSQL+`
                ORDER BY h.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 4`, owner, string(keys), local)
				if err != nil {
					t.Fatal(err)
				}
				var expect []string
				for rows.Next() {
					var s string
					if err = rows.Scan(&s); err != nil {
						t.Fatal(err)
					}
					expect = append(expect, s)
				}
				if err = rows.Err(); err != nil {
					t.Fatal(err)
				}
				rows.Close()
				got, err := recall(t.Context(), db, owner, q, local)
				if err != nil || !slices.Equal(expect, got) {
					t.Fatalf("query=%q local=%t owner=%s want=%v got=%v err=%v", q, local, owner, expect, got, err)
				}
			}
		}
	}
}
