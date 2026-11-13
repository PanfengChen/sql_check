#!/bin/bash

# env setting
source `pwd`/env_vars

# 生成日志文件名
log_filename="`pwd`/all_detail_log_$(date "+%Y%m%d%H%M%S").log"

# 指定输入文件
INPUT_FILE="rules.list"

# Define ANSI escape sequences for colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RESET='\033[0m'  # Reset color to default


# check database connection
echo ''
echo '-----------------------------------------------------------'
echo -e "The Target Database Connect Check ............."
echo -e "DB Connection: mysql -h "$HOST" -P "$PORT" -u "$USER""
conneciton_flag=$(mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" -N -e "select ifnull(count(*),0) from mysql.user" 2>/dev/null)
if [ -z "$conneciton_flag" ] ; then
   echo -e  "${RED}DB Conenct Failed, Please check!!!${RESET}"
   exit;
else
   echo -e  "${GREEN}DB Conenct Successfully!!!${RESET}"
   echo ''
fi


# 初始化计数器
counter=0
# 分值汇总
score_sum=0

################################################################################## 劣质SQL检查 ##################################################################################
mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" 2>/dev/null -N -e "select user from mysql.user;" | while read -r line
do
user_list="'$line'"
# 重置计数器
counter=0
score_sum=0
in_poor_sql_section=0

# 读取文件并逐行处理
while IFS='|' read -r score name sql; do
  if [ -z "$name" ]; then
    echo "" |tee -a  $log_filename
    continue;  
  elif [ "$name" == "[劣质SQL检查]" ]; then
    in_poor_sql_section=1
    echo -e "${RED}=========================================================================== 劣质SQL检查 ===========================================================================${RESET}" |tee -a  $log_filename
    echo -e "${RED}用户：$user_list${RESET}" |tee -a  $log_filename
    echo "---------------------------------------"
    printf "${GREEN}%-20s${RESET}: ${GREEN}%s${RESET}\n" "Scan Time Range" "[${begin_time}] ~ [${end_time}]"
    printf "${GREEN}%-20s${RESET}: ${GREEN}%s${RESET}\n" "SQL Exclude Keywords" "${sql_exclude_keywords}"    
    echo ''
    continue
   
  elif [ "$name" == "[对象规范检查]" ]; then
    # 遇到对象规范检查标题，退出劣质SQL检查
    in_poor_sql_section=0
    break
  else   
    # 只有在劣质SQL检查部分且计数器小于6时才处理
    if [ $in_poor_sql_section -eq 1 ] && [ $counter -lt 5 ]; then
        # 计算器累加
        counter=$((counter + 1))
        # 替换SQL中的变量
        sql=$(eval "echo \"$sql\"")
        name=$(eval "echo \"$name\"")
        # 使用 MySQL 客户端连接到 TiDB 并执行 SQL
        result=$(mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" -N -e "$sql" 2>/dev/null)
        result=${result:-0}  # 如果结果为空则设为0

        # 安全计算得分（处理空值和无效输入）
        score_result=$(echo "scale=2; $result * $score" 2>/dev/null | bc || echo "0")
        score_result=${score_result:-0}  # 如果计算失败则设为0

        # 累加总分（处理空值和无效输入）
        score_sum=$(echo "scale=2; $score_sum + $score_result" 2>/dev/null | bc || echo "$score_sum")
        score_sum=${score_sum:-0}

        # 生成sql_mx（将count(distinct digest)替换为*）
        sql_mx=$(echo "$sql" | sed 's/count(distinct digest)/*/g')

        # 计算名称字符串的实际显示宽度
        # 中文字符宽度占2，英文字符宽度占1
        display_length=$(echo -n "$name" | awk '{ len=0; for(i=1;i<=length;i++) { c=substr($0,i,1); len+=((c ~ /[一-龥]/) ? 2 : 1); } print len}')

        # 设置总宽度
        total_width=90

        # 计算填充宽度
        padding_width=$((total_width - display_length))

        # 检查 SQL 执行是否成功并输出结果
        if [ $? -eq 0 ]; then
           printf "检查项-%02d：%s%*s 分值系数：%-10.2f  检查结果：%-10d    得分: %-10.2f\n" "$counter" "$name" "$padding_width" "" "$score" "$result" "-$score_result" |tee -a  $log_filename
           mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" --table -e "$sql_mx" 2>/dev/null >>  $log_filename
        else
            printf "检查项-%02d：%s%*s 检查结果：执行失败\n" "$counter" "$name" "$padding_width" "" |tee -a  $log_filename
        fi
    fi
  fi
done < "$INPUT_FILE"

# 显示劣质SQL检查的总分
if [ $counter -gt 0 ]; then
  if [ $(echo "$score_sum == 0" | bc) -eq 1 ]; then
    printf "${RED}劣质SQL总分：%.1f ${RESET}\n" "$score_sum" |tee -a  $log_filename
  else
    printf "${RED}劣质SQL总分：-%.1f ${RESET}\n" "$score_sum" |tee -a  $log_filename
  fi
  echo "" |tee -a  $log_filename
fi

done

################################################################################## 对象规范检查 ##################################################################################
mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" 2>/dev/null -N -e "select SCHEMA_NAME from information_schema.SCHEMATA where SCHEMA_NAME not in ('INFORMATION_SCHEMA','METRICS_SCHEMA','PERFORMANCE_SCHEMA','mysql','test','sys');" | while read -r line
do
db_list="'$line'"
# 重置计数器
counter=0
score_sum=0
in_object_section=0

# 读取文件并逐行处理
while IFS='|' read -r score name sql; do
  if [ -z "$name" ]; then
    echo "" |tee -a  $log_filename
    continue;
  elif [ "$name" == "[劣质SQL检查]" ]; then
    # 不处理劣质SQL检查部分
    continue

  elif [ "$name" == "[对象规范检查]" ]; then
    # 设置对象规范检查开始标志
    in_object_section=1
    echo -e "${RED}=========================================================================== 对象规范检查 ===========================================================================${RESET}" |tee -a  $log_filename
    echo -e "${RED}数据库列表：$db_list${RESET}" |tee -a  $log_filename
    echo "---------------------------------------"
    continue
  else
    # 只有在对象规范检查开始后才处理检查项
    if [ $in_object_section -eq 1 ]; then
        # 计算器累加
        counter=$((counter + 1))
        # 替换SQL中的变量
        sql=$(eval "echo \"$sql\"")
        name=$(eval "echo \"$name\"")
        # 使用 MySQL 客户端连接到 TiDB 并执行 SQL
        result=$(mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" -N -e "$sql" 2>/dev/null)
        result=${result:-0}  # 如果结果为空则设为0

        # 安全计算得分（处理空值和无效输入）
        score_result=$(echo "scale=2; $result * $score" 2>/dev/null | bc || echo "0")
        score_result=${score_result:-0}  # 如果计算失败则设为0

        # 累加总分（处理空值和无效输入）
        score_sum=$(echo "scale=2; $score_sum + $score_result" 2>/dev/null | bc || echo "$score_sum")
        score_sum=${score_sum:-0}

        # 生成sql_mx（将count(*)替换为*）
        sql_mx=$(echo "$sql" | sed 's/count(\*)/*/g')

        # 计算名称字符串的实际显示宽度
        # 中文字符宽度占2，英文字符宽度占1
        display_length=$(echo -n "$name" | awk '{ len=0; for(i=1;i<=length;i++) { c=substr($0,i,1); len+=((c ~ /[一-龥]/) ? 2 : 1); } print len}')

        # 设置总宽度
        total_width=90

        # 计算填充宽度
        padding_width=$((total_width - display_length))

        # 检查 SQL 执行是否成功并输出结果
        if [ $? -eq 0 ]; then
           printf "检查项-%02d：%s%*s 分值系数：%-10.2f  检查结果：%-10d    得分: %-10.2f\n" "$counter" "$name" "$padding_width" "" "$score" "$result" "-$score_result" |tee -a  $log_filename
           mysql -h "$HOST" -P "$PORT" -u "$USER" -p"$PASSWORD" --table -e "$sql_mx" 2>/dev/null >>  $log_filename
        else
            printf "检查项-%02d：%s%*s 检查结果：执行失败\n" "$counter" "$name" "$padding_width" "" |tee -a  $log_filename
        fi
    fi
  fi
done < "$INPUT_FILE"

# 显示对象规范检查的总分
if [ $counter -gt 0 ]; then
  if [ $(echo "$score_sum == 0" | bc) -eq 1 ]; then
    printf "${RED}对象规范检查总分：%.1f ${RESET}\n" "$score_sum" |tee -a  $log_filename
  else
    printf "${RED}对象规范检查总分：-%.1f ${RESET}\n" "$score_sum" |tee -a  $log_filename
  fi
  echo "" |tee -a  $log_filename
fi

done

echo ""
echo -e "${GREEN}明细日志: $log_filename${RESET}"
printf "\n\n"
