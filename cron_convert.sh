#!/bin/bash

# 从 run.yml 中读取唯一的 cron 表达式
function get_current_cron {
  local cron_count
  local cron_str

  cron_count=$(awk '$1 == "-" && $2 == "cron:" { count++ } END { print count+0 }' .github/workflows/run.yml)

  if [ "$cron_count" -ne 1 ]; then
    echo "错误：run.yml 中应当且只能存在一条 cron 配置，实际找到 ${cron_count} 条。" >&2
    return 1
  fi

  cron_str=$(awk '$1 == "-" && $2 == "cron:" {
    gsub(/\047/, "", $3)
    print $3
  }' .github/workflows/run.yml)

  if ! validate_cron "$cron_str"; then
    echo "错误：run.yml 中的 cron 表达式无效：${cron_str}" >&2
    return 1
  fi

  echo "$cron_str"
}

# 校验 cron 表达式
# 当前脚本只支持：分钟 + 逗号分隔的 UTC 小时 + 每日执行
function validate_cron {
  local cron_str="$1"

  echo "$cron_str" | awk '
  NF != 5 {
    exit 1
  }

  $1 !~ /^[0-9]+$/ || $1 < 0 || $1 > 59 {
    exit 1
  }

  $2 !~ /^[0-9]+(,[0-9]+)*$/ {
    exit 1
  }

  {
    count = split($2, hours, ",")

    for (i = 1; i <= count; i++) {
      if (hours[i] < 0 || hours[i] > 23) {
        exit 1
      }

      if (i > 1 && hours[i] <= hours[i-1]) {
        exit 1
      }
    }
  }

  $3 != "*" || $4 != "*" || $5 != "*" {
    exit 1
  }
  '
}

function inspect_hours {
  local cron_str="$1"
  local cron_hours

  cron_hours=$(echo "$cron_str" | awk '{print $2}')
  echo "$cron_hours"
}

function inspect_next {
  local cron_str="$1"
  local minute
  local hour
  local cron_minute
  local cron_hours
  local next_exec_hour

  cron_str="${cron_str//\'/}"

  minute=$(TZ=UTC date '+%M')
  minute=$((10#$minute))

  hour=$(TZ=UTC date '+%H')
  hour=$((10#$hour))

  cron_minute=$(echo "$cron_str" | awk '{print $1}')
  cron_hours=$(echo "$cron_str" | awk '{print $2}')

  next_exec_hour=$(echo "$cron_hours" | awk \
    -v min="$minute" \
    -v hour="$hour" \
    -v cron_min="$cron_minute" \
    -F ',' '{
      for (i=1;i<=NF;i++) {
        if ($i>hour || $i==hour && cron_min>min) {
          print $i
          break
        }
      }
    }')

  if test -z "$next_exec_hour"; then
    next_exec_hour=$(echo "$cron_hours" | awk -F ',' '{print $1}')
  fi

  echo "next exec time: UTC($next_exec_hour:$cron_minute) 北京时间($(((next_exec_hour + 8) % 24)):$cron_minute)"
}

function hours_except_now {
  local cron_hours="$1"
  local hour
  local except_current_hours
  local result=""

  hour=$(TZ=UTC date '+%H')
  hour=$((10#$hour))

  except_current_hours=$(echo "$cron_hours" | awk -v hour="$hour" -F ',' '{
    for (i=1;i<=NF;i++) {
      if ($i!=hour) {
        print $i
      }
    }
  }')

  while IFS= read -r line; do
    if [ -z "$line" ]; then
      continue
    fi

    if [ -z "$result" ]; then
      result="$line"
    else
      result="$result,$line"
    fi
  done <<< "$except_current_hours"

  if test -z "$result"; then
    # 只有一个小时，或者所有小时均被排除时，直接返回原值
    result="$cron_hours"
  fi

  echo "$result"
}

function convert_utc_to_shanghai {
  local cron_str="$1"
  local minute
  local hours
  local lines
  local result=""

  cron_str="${cron_str//\'/}"

  echo "UTC时间: ${cron_str}"

  minute=$(echo "$cron_str" | awk '{print $1}')
  hours=$(echo "$cron_str" | awk '{print $2}')

  lines=$(echo "$hours" | awk -F ',' '{
    for (i=1;i<=NF;i++) {
      print ($i+8)%24
    }
  }')

  while IFS= read -r line; do
    if [ -z "$result" ]; then
      result="$line"
    else
      result="$result,$line"
    fi
  done <<< "$lines"

  echo "北京时间: $minute $result * * *"
}

function persist_execute_log {
  local event_name="$1"
  local new_cron_hours="$2"
  local current_cron
  local cron_hours
  local os
  local sed_prefix
  local new_cron

  # 先检查原始 cron，避免无效配置继续执行
  current_cron=$(get_current_cron) || return 1

  cron_hours=$(inspect_hours "$current_cron")

  # 如果设置了 CRON_HOURS，则使用指定小时，并排除当前 UTC 小时
  if test -n "$new_cron_hours"; then
    if ! validate_cron "0 $new_cron_hours * * *"; then
      echo "错误：CRON_HOURS 配置无效：${new_cron_hours}" >&2
      return 1
    fi

    cron_hours=$(hours_except_now "$new_cron_hours")
  fi

  # 生成随机分钟，保留原有随机分钟机制
  new_cron="$((RANDOM % 59)) ${cron_hours} * * *"

  if ! validate_cron "$new_cron"; then
    echo "错误：生成的新 cron 表达式无效：${new_cron}" >&2
    return 1
  fi

  # 修改前记录系统时间及原始 cron
  {
    echo "trigger by: ${event_name}"
    echo "current system time:"
    TZ='UTC' date "+%y-%m-%d %H:%M:%S" | xargs -I {} echo "UTC: {}"
    TZ='Asia/Shanghai' date "+%y-%m-%d %H:%M:%S" | xargs -I {} echo "北京时间: {}"
    echo "current cron:"
    convert_utc_to_shanghai "$current_cron"
  } > cron_change_time

  # 兼容 Linux 和 macOS 的 sed 参数
  os=$(uname -s)
  sed_prefix=(sed -i)

  if [[ "$os" == "Darwin" ]]; then
    sed_prefix=(sed -i '')
  fi

  # 替换 run.yml 中的 cron
  "${sed_prefix[@]}" -E \
    "s/(- cron: ')[0-9]+( [^[:space:]]+ \* \* \*')/\1$((RANDOM % 59)) ${cron_hours} * * *'/g" \
    .github/workflows/run.yml

  # 重新读取并校验修改后的 cron
  current_cron=$(get_current_cron) || {
    echo "错误：修改后无法读取有效 cron 配置。" >&2
    return 1
  }

  {
    echo "next cron:"
    convert_utc_to_shanghai "$current_cron"
    inspect_next "$current_cron"
  } >> cron_change_time

  echo "cron 更新成功：${current_cron}"
}
